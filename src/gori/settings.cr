require "json"
require "./paths"
require "./open_lock"
require "./sidecar_file"
# The global-rule re-spelling `load` runs when `env.syntax` is absent. Required HERE rather than
# left to `src/gori.cr`: this file NAMES `EnvMigration::GlobalReport`, and the bench harnesses (and
# other small entry points) require settings.cr directly without the umbrella.
require "./env_migration/globals"

module Gori::Settings
  # A section of scalar fields with factory defaults, as one table, so its factory reset and
  # its writer cannot drift apart. Generates `reset_<name>` (every field back to its default)
  # and `serialize_<name>` (the `key` object, omitted entirely while every field sits at its
  # default, so a quiet install writes nothing and the 3-way merge has nothing to reconcile).
  # Each field is `{"json_key", getter, DEFAULT}`; the setter is the getter less any `?`.
  # Parsing stays hand-written beside the table: nearly every field clamps or normalizes.
  # Defined before the section files below, which call it at their top level.
  # These objects hold independent fields. Their serializers omit the entire object at
  # factory defaults, so the merge needs the same defaults to compare the first/last edit.
  PREFERENCE_DEFAULTS = {} of String => Hash(String, JSON::Any)

  private macro defaulted_section(name, key, *fields)
    PREFERENCE_DEFAULTS[{{ key }}] = {
      {% for f in fields %}
        {{ f[0] }} => JSON::Any.new({{ f[2] }}),
      {% end %}
    }

    private def self.reset_{{ name.id }} : Nil
      {% for f in fields %}
        self.{{ f[1].id.gsub(/\?$/, "") }} = {{ f[2] }}
      {% end %}
    end

    private def self.serialize_{{ name.id }}(j : JSON::Builder) : Nil
      return if {{ fields.map { |f| "#{f[1]} == #{f[2]}" }.join(" && ").id }}
      j.field {{ key }} do
        j.object do
          {% for f in fields %}
            j.field {{ f[0] }}, {{ f[1] }}
          {% end %}
        end
      end
    end
  end
end

require "./settings/network"
require "./settings/upstream_rules"
require "./settings/project_network"
require "./settings/outbound_tls"
require "./settings/retention"
require "./settings/listeners"
require "./settings/env"
require "./settings/scan_rules"
require "./settings/oast_providers"
require "./settings/display"
require "./settings/privacy"
require "./settings/companion"
require "./settings/mcp"
require "./settings/tabs"
require "./settings/keymap"
require "./settings/decoder"
require "./settings/rewriter"
require "./settings/hooks"
require "./settings/colormarker"
require "./settings/saved_views"
require "./settings/miner"
require "./settings/probe"
require "./settings/discover"
require "./settings/update"
require "./settings/fuzzer"
require "./settings/redaction"
require "./settings/import_diff"

module Gori
  # Global, persisted user settings — the editable runtime CONFIG for one gori
  # process (the `settings:*` command-palette entries control this). Split into the
  # section files required above: network, editor/display, keymap/hotkeys, tabs,
  # tool defaults, rules and integrations. Persisted as JSON at
  # <config_dir>/settings.json.
  #
  # Loaded once at startup (CLI flags then override the bind in memory); the
  # Settings UI edits these class properties and calls `save`. `upstream_proxy` is
  # read live by Upstream.dial, so changing it applies immediately; `bind_host`/
  # `bind_port` are applied by App on the next project open (the live proxy keeps
  # its current bind).
  #
  # The module body is split across src/gori/settings/*.cr, each reopening
  # `module Gori::Settings` with one section's class_property declarations plus its
  # parse_*/serialize_*/save_* helpers (see each file's header comment for its
  # section). This file keeps only the orchestration shared by every section: path
  # resolution, load, save, the 3-way merge-with-disk, the top-level serialize
  # dispatcher, and the couple of generic JSON-parsing helpers (load_bool/
  # normalize_os) reused across sections.
  module Settings
    # THIS process's own serialization of the state it last read from (or wrote to) disk;
    # nil = never loaded. It's the 3-way-merge BASE at save time: a top-level section this
    # process didn't change (in-memory == base) yields to whatever is on disk now, so a
    # concurrent writer's unrelated edit isn't clobbered by this process persisting one
    # unrelated field.
    #
    # SERIALIZATION, not the raw file text, and that distinction is the whole guarantee.
    # `mine` is always gori's canonical form, so basing on the operator's raw text makes the
    # test "is my form of this section byte-identical to how they happened to write it?" —
    # which is false for every section written in a valid but non-canonical spelling
    # (`listeners` entries omitting the defaulted `"mode"`, a key gori does not know, a
    # `target_port: 0` gori drops). Such a section then reads as "this process changed it",
    # so gori WINS the merge and a hand edit made in between is silently deleted. That is
    # exactly the clobber `listener_error`'s `among:` comment (settings/listeners.cr) and
    # #508 are written around, reached through the base rather than through a write-back.
    @@loaded_raw : String? = nil
    # The raw spelling of preference fields normalized on load. Returning the whole panel
    # to defaults removes those known values, while retaining a peer edit we never loaded.
    @@loaded_preferences = {} of String => JSON::Any
    # A corrupt load can merge later edits against its defaults, but those defaults
    # do not establish which permissions or preferences the unread document held.
    @@load_corrupt = false

    # `load` read a file but could not finish applying it: some section raised and every
    # section BELOW it is sitting at its factory default. While this is set, `save` refuses —
    # a document assembled from half the operator's file and half the factory defaults must
    # never be written back over the real one, whatever the merge would do with it.
    #
    # A separate flag rather than a nil base, because the base protects nothing here: with
    # base = the raw text, an abandoned section is either absent from `serialize` (chosen nil
    # → dropped) or holds a default (!= base → "mine wins"), so the 3-way merge deletes the
    # same sections it would delete with no base at all. The only safe answer is not to write.
    # Contrast the unparseable-file path (`load_root`), where nothing was applied from disk at
    # all and the next save is a deliberate clean write.
    @@load_partial = false

    # A settings file is THERE and `load_raw` could not read a byte of it — EACCES on a file a
    # `sudo gori` left root-owned, a `--config` naming a directory, a transient I/O error. The
    # separate flag exists because that rescue leaves no `.corrupt` copy (`load_root` writes one
    # where a PARSE fails, and this never got that far), so nothing of the operator's file is
    # kept anywhere. `save` and `reset_to_factory` both refuse on it; `load_degraded?` folds it
    # in with two other cases.
    @@load_unreadable = false

    # An explicit settings file for THIS process (`gori --config PATH`), overriding both
    # $GORI_CONFIG and the default under GORI_HOME. Set once from CLI.run before any
    # subcommand dispatch, so every surface — TUI, `gori run`, `gori mcp` — reads the same
    # file. Orthogonal to GORI_HOME on purpose: pointing at a different config must not also
    # relocate the CA, the project databases, the themes and the wordlists, which is the only
    # thing GORI_HOME could do before this.
    @@path_override : String? = nil

    def self.path_override=(p : String?) : String?
      @@path_override = p.try(&.presence)
    end

    # The `--config PATH` this process was started with, or nil. Distinct from `path`, which
    # answers where settings live after every fallback: a surface that has to REPRODUCE the
    # invocation (`gori mcp --install-*` writing the argv a client will spawn) must carry only
    # what was explicitly asked for, not bake in a default that should stay a default.
    def self.path_override : String?
      @@path_override
    end

    def self.path : String
      @@path_override || ENV["GORI_CONFIG"]?.presence || File.join(Paths.home_dir, "settings.json")
    end

    # Was this process pointed at a settings file BY NAME (`gori --config PATH`, `$GORI_CONFIG`),
    # rather than falling back to the one under GORI_HOME?
    #
    # It is the question "there is no file here" cannot be answered without. At the HOME-DERIVED
    # default path, an absent settings.json is a DATE — a fresh home, or a headless install from
    # before namespaces — and adopting the new grammar plus re-spelling the projects is the whole
    # upgrade. At a path the operator TYPED, the same absence is a typo: the real settings.json is
    # still sitting under GORI_HOME saying `bare`, and adopting namespaced off a misspelled
    # `--config` would re-spell that install's project databases against a file gori never read —
    # and the next ordinary run, reading the real `bare` again, would reverse it lossily.
    def self.explicit_path? : Bool
      !(@@path_override || ENV["GORI_CONFIG"]?.presence).nil?
    end

    # Load persisted values into the class properties. Tolerant: a missing or
    # malformed file leaves the defaults (or CLI-provided values) in place.
    # A profile diff must leave even a corrupt or pre-migration settings file alone.
    def self.load(*, read_only : Bool = false) : Nil
      @@loaded_raw = nil
      @@loaded_preferences.clear
      @@mcp_features_malformed = false
      @@mcp_permissions_malformed = false
      @@load_corrupt = false
      @@load_partial = false
      @@load_unreadable = false
      @@env_syntax_unread = nil
      reset_upstream_route_errors
      # A full load rewrites every section's class properties, including the two
      # `reload_section` folds and caches. Dropping the cache here keeps "we already folded
      # these bytes" from outliving the memory it was an assertion about — a load that ends in
      # `@@load_partial` leaves sections at their factory DEFAULTS, and a stale cache entry
      # would then let the next tick skip the fold that repairs one.
      forget_reloaded_sections
      @@load_warning = nil # cleared here, not in load_root, so a file that is fixed OR removed drops it
      # Reset per home: `load` runs repeatedly over DIFFERENT homes in one process (the project
      # picker, `--config`, the spec suite), and "where did the grammar come from" must never be
      # the previous home's answer — it is what decides whether this one's projects get rewritten.
      self.env_syntax_origin = EnvSyntaxOrigin::Absent
      raw = load_raw
      unless raw
        # No file yet (first run — keep defaults, nothing to protect) or one that is there and
        # could not be READ (`@@load_unreadable`: everything below is at a factory default over
        # a file whose contents nobody has seen).
        @@load_unreadable = File.exists?(path)
        # Said, because `save` now refuses on it and a refusal nobody can explain is a mystery
        # "could not save settings" on every toggle.
        if @@load_unreadable
          note_load_warning("settings: #{path} exists but could not be read — using defaults " \
                            "for this run, and this run will not overwrite that file")
        else
          # No file is a state with a perfectly good base: the defaults this process now holds.
          # Left nil, `merge_with_disk` had nothing to merge against, so the first save wrote
          # this process's defaults WHOLE over a file a peer created in the meantime — a
          # `gori mcp` started on a fresh home erased the wizard's theme, bind and listeners
          # the moment the agent saved a colour rule. Before the adoption below, for the reason
          # `load` re-bases before it: a rewrite it makes is a genuine change.
          @@loaded_raw = serialize
        end
        # "No file at the default path" and "no file at the path you named" are different facts —
        # see `explicit_path?`. Only the first one is a date gori may act on.
        adopt_env_syntax_for_absent_key(read_only, absent_explicit: !@@load_unreadable && explicit_path?)
        return
      end
      root = load_root(raw, read_only)
      unless root
        # If a peer repairs the file before we save, only changes relative to the
        # fallback state (including the recovered token grammar) belong to us.
        @@load_corrupt = true
        @@loaded_raw = serialize
        return
      end
      @@mcp_features_malformed = malformed_mcp_features?(root.as_h?.try(&.["mcp_features"]?))
      @@mcp_permissions_malformed = malformed_mcp_features?(root.as_h?.try(&.["mcp_permissions"]?))
      begin
        apply_sections(root)
        # THE absence rule (see `parse_env` for why it cannot live there): a settings file read IN
        # FULL that does not name a grammar PREDATES namespaces, so what its stored tokens are
        # spelled in is bare. Assigned here — not left at whatever is in memory — because `load`
        # runs repeatedly over DIFFERENT homes in one process (the project picker, `--config`, the
        # spec suite).
        #
        # Only the READING is settled here. The adoption (and the migration it pulls) happens
        # after the re-base below, and the order is load-bearing: the base is our serialization of
        # what DISK said, so bare + un-migrated rules have to be what `@@loaded_raw` describes, or
        # the 3-way merge reads the rewrite as "this process did not touch that section" and takes
        # disk's un-migrated copy straight back over it.
        #
        # A key that is PRESENT but not a readable grammar does NOT come through here: `parse_env`
        # has assigned the default and marked the origin `Unreadable`, and nothing may be rewritten
        # against a value gori had to guess.
        self.env_syntax = Env::Syntax::Bare if env_syntax_origin.absent?
      rescue
        # A malformed individual section — keep whatever loaded so far, and remember that this
        # is only HALF the operator's file: every section below the raising line is at its
        # factory default now, so `save` must not write this state back (see `@@load_partial`).
        # Say so as well, on the same channel `load_root` uses: the silent version of this was
        # the #594 data loss, where `gori settings import` reported success while replacing a
        # live config with defaults.
        #
        # Scoped to `apply_sections` ALONE, not to the whole method. `serialize` below runs
        # only after every section applied, so a raise there leaves nothing at a default —
        # latching the flag for it would refuse every save for the rest of the process over
        # a file that was read in full.
        @@load_partial = true
        # Half a file proves nothing about the grammar, so the origin says `Unreadable` and no
        # project database is re-spelled off this run (`env_syntax_stated?`).
        #
        # The VALUE, though, is only reset when nothing read it. `parse_env` runs in the MIDDLE of
        # `apply_sections`, so a section BELOW it raising left a grammar the file genuinely stated
        # — and overwriting it with a constant made this run read every token in every project
        # under a grammar the operator's own file contradicts, over an unrelated malformed section.
        # A `bare` opt-out torn by a bad `listeners` entry is the case: it came back namespaced.
        # Only an origin still `Absent` (nothing assigned it) gets the fallback, and the fallback is
        # `UNREADABLE_ENV_SYNTAX` for the same reason `recover_env_syntax_from_corrupt` uses it.
        self.env_syntax = UNREADABLE_ENV_SYNTAX if env_syntax_origin.absent?
        self.env_syntax_origin = EnvSyntaxOrigin::Unreadable
        note_load_warning("settings: #{path} could not be read in full — the sections gori did " \
                          "not reach are at their factory defaults, so this run will not overwrite that file")
        return
      end
      # Re-base on our OWN serialization of what we just read, the same rule `save` applies
      # to `mine`. See `@@loaded_raw` for why the raw text cannot be the base.
      @@loaded_raw = serialize
      @@loaded_preferences = root.as_h.select { |key, _| PREFERENCE_DEFAULTS.has_key?(key) }
      # LAST, so the re-base above describes the file as it was READ and the rewrite below is a
      # genuine change to the `env` and `rewriter` sections rather than a no-op the merge discards.
      adopt_env_syntax_for_absent_key(read_only) if env_syntax_origin.absent?
    rescue
      # `serialize` raised. Every section from disk is already
      # applied by here, so the in-memory state is whole and `save` stays allowed — a
      # re-base that could not be computed only costs the merge its base, which is the same
      # position a first run is in. Swallowed, as it was before the partial-load guard
      # existed; `@@loaded_raw` staying nil already reports it through `load_degraded?`.
      nil
    end

    # `env.syntax` is not in this settings file (or there is no file at all). That is not a
    # grammar, it is a DATE: the file predates namespaces, so whatever tokens this install has are
    # spelled bare. Adopt `env_syntax_when_absent` (namespaced, for everyone), re-spell the global
    # rewrite rules on the way, and write the key down so the question is never asked again.
    #
    # There are TWO exceptions, and both leave the origin `Unreadable` so that
    # `env_syntax_stated?` is false and nothing — no project database, no global rule — is
    # re-spelled off this run:
    #
    #   * `@@load_unreadable` — a settings.json IS there and could not be read (EACCES on a file a
    #     `sudo gori` left root-owned, a `--config` naming a directory). It may well say `bare`, so
    #     this home is left reading tokens the way its projects are most likely to be spelled: no
    #     project database is touched over a permissions problem.
    #   * `absent_explicit` — nothing at a path the operator NAMED (`--config /tmp/typo.json`,
    #     `$GORI_CONFIG`). Absence is only a date at the home-derived DEFAULT path; at a typed one
    #     it says nothing about this install, whose real settings.json is still under GORI_HOME.
    #     Adopting off it would re-spell that install's projects against a file gori never read,
    #     and the next ordinary run would reverse it lossily. Said out loud, because a `--config`
    #     that names nothing is a mistake worth one line.
    #
    # The PROJECT databases are not this method's business. Each one carries its own marker and is
    # reconciled the first time it is opened (`EnvMigration.reconcile`), because that is the only
    # moment gori knows which project it is allowed to write to.
    #
    # A failed write is not fatal: the grammar applies to this run either way, and the next start
    # re-derives the same answer from the same file.
    private def self.adopt_env_syntax_for_absent_key(read_only : Bool, absent_explicit : Bool = false) : Nil
      if absent_explicit
        self.env_syntax = UNREADABLE_ENV_SYNTAX
        self.env_syntax_origin = EnvSyntaxOrigin::Unreadable
        @@env_syntax_unread = {nil.as(JSON::Any?)}
        note_load_warning("settings: #{path} does not exist and gori was pointed at it by name " \
                          "(--config / $GORI_CONFIG) — reading tokens as " \
                          "#{UNREADABLE_ENV_SYNTAX.to_s.downcase} for this run and re-spelling " \
                          "nothing, since an absence there says nothing about this install's " \
                          "stored tokens. Fix the path, or drop the flag to use the settings " \
                          "under GORI_HOME")
        return
      end
      if @@load_unreadable
        self.env_syntax = UNREADABLE_ENV_SYNTAX
        self.env_syntax_origin = EnvSyntaxOrigin::Unreadable
        return
      end
      target = env_syntax_when_absent
      self.env_syntax = target
      self.env_syntax_origin = EnvSyntaxOrigin::Absent
      # Bare is what absence already meant, so there is nothing to re-spell and nothing to write —
      # which is also what keeps a spec home (pinned bare) from growing a settings.json.
      return if target.bare?
      report = EnvMigration.migrate_global_rules(from: Env::Syntax::Bare, to: target, backup: !read_only)
      return if read_only
      @@env_syntax_global_migration = report
      # ONLY when the rewrite actually moved a rule. A `load` that WRITES is not a read, and an
      # unconditional save here was one:
      #
      #   * it created settings.json on a home that has none, which is the exact test the TUI's
      #     first-run wizard is gated on (`app.cr`: `File.exists?(Settings.path)`) — so the very
      #     first `gori` on a fresh machine adopted the grammar, wrote the file, and skipped the
      #     wizard;
      #   * and it created the parent directory of a `--config` that names a path that does not
      #     exist, during read-only commands (`gori run history list --config /tmp/nope.json`).
      #
      # Adopting in MEMORY costs nothing to leave unwritten: `serialize_env` always emits
      # `env.syntax`, so the first ordinary save this install makes for any other reason persists
      # it, and until then every start re-derives the same answer from the same absence. A
      # re-spelling of the global rules is the one thing that MUST be persisted — those bytes are
      # now different from the file's, and `migrate_global_rules` has already put the
      # `settings.json.pre-namespaced-<ts>` copy beside it (only if the file can be written; see
      # `backup_settings_file`).
      return unless report
      # And `save` ANSWERS. A false here is the whole failure: the rules are re-spelled in memory —
      # which this run needs, since it reads the new grammar — while the file still holds the old
      # spelling, so the next start re-derives the same absence and tries again. Silently, on every
      # invocation, for as long as the permissions problem lasts. Said on the channel every other
      # degraded load uses.
      return if save
      note_load_warning("settings: the global rewrite rules were re-spelled to " \
                        "#{EnvMigration.spelling(target)} for this run, but #{path} could not be " \
                        "written — the file still holds the old spelling, so every start will " \
                        "re-spell them again. Fix the permissions on that file, or re-run " \
                        "`gori settings env-syntax #{target.to_s.downcase}` once it is writable")
    end

    # What the last `load`'s global-rule re-spelling did, or nil when it did nothing. Read by the
    # surfaces that report it — one line, once, next to the per-project lines (see
    # `EnvMigration::GlobalReport`). Cleared by whoever reports it, so a second surface in the same
    # process does not say it twice.
    @@env_syntax_global_migration : EnvMigration::GlobalReport? = nil

    def self.take_env_syntax_global_migration : EnvMigration::GlobalReport?
      report = @@env_syntax_global_migration
      @@env_syntax_global_migration = nil
      report
    end

    # Read each top-level section of a parsed settings document into the class properties.
    # Split out of load so load stays a small read → parse → apply flow.
    # Not private: import_document reuses it, so a profile import runs the SAME per-section
    # readers as a normal load rather than a parallel implementation that could drift.
    # An Int32 field that cannot raise. `JSON::Any#as_i?` is `as?(Int).try(&.to_i)`, and
    # `to_i` on an Int64 outside Int32 raises OverflowError — so a value in the
    # Int32::MAX < |v| <= Int64::MAX band (larger fails in JSON.parse and takes the
    # documented .corrupt path) aborted apply_sections partway. Everything after the
    # raising line then kept its factory default, and the next `save` wrote those defaults
    # over the operator's file: `merge_with_disk` short-circuits on `disk == base` and
    # returns `mine`, so the 3-way merge never gets a chance to preserve the lost sections.
    # Out-of-range reads as absent, which is what every caller's `|| default` already means.
    # Public: the TUI tools restore a persisted (or archive-imported) config blob the same way.
    def self.int_field(node : JSON::Any, key : String) : Int32?
      node[key]?.try(&.as_i?)
    rescue OverflowError
      nil
    end

    # Same guard for the sections that have already unwrapped their node to a Hash.
    def self.int_field(node : Hash(String, JSON::Any), key : String) : Int32?
      node[key]?.try(&.as_i?)
    rescue OverflowError
      nil
    end

    # The section node at `key`, but ONLY when it is a JSON OBJECT — nil for a scalar, an array
    # or null. `JSON::Any#[]?(String)` RAISES on a non-object ("Expected Hash for
    # #[]?(key : String), not String"), and a raise inside `apply_sections` abandons every
    # section BELOW it: `Settings.load`'s blanket rescue then returns with `env` (vars AND their
    # token VALUES), `hostname_overrides`, `scan_rules`, `oast_providers`, `hotkeys`, `listeners`,
    # `retention` and the rest at factory defaults, and the first later `save` writes those
    # defaults OVER the operator's file. That is the shipped failure #594 fixed, reached through a
    # different coercion: one `"editor": "nvim"` — or a `gori settings import` of a profile with
    # one, since `CLI` validates only that the TOP level is an object — was enough.
    #
    # Returns `JSON::Any` rather than the unwrapped Hash so the section bodies and their
    # `load_bool` / `parse_tls_passthrough` helpers keep their existing signatures. The sections
    # whose parse helper already begins `node.try(&.as_h?)` were never exposed; these four
    # dereferenced the node directly.
    private def self.object_section(root : JSON::Any, key : String) : JSON::Any?
      node = root[key]?
      node && node.as_h? ? node : nil
    end

    protected def self.apply_sections(root : JSON::Any) : Nil
      # All four of these dereference their node directly — see `object_section`.
      if net = object_section(root, "network")
        self.bind_host = net["bind_host"]?.try(&.as_s?) || bind_host
        self.bind_port = valid_port(int_field(net, "bind_port")) || bind_port
        apply_upstream_proxy(net["upstream_proxy"]?)
        self.verify_upstream = load_bool(net, "verify_upstream", verify_upstream?)
        # The PROXY leg's own trust policy, kept next to (never folded into) verify_upstream —
        # see DEFAULT_UPSTREAM_PROXY_CA for why the two legs do not share a switch.
        self.upstream_proxy_ca = net["upstream_proxy_ca"]?.try(&.as_s?).try(&.strip) || upstream_proxy_ca
        self.upstream_proxy_insecure = load_bool(net, "upstream_proxy_insecure", upstream_proxy_insecure?)
        self.serve_landing = load_bool(net, "serve_landing", serve_landing?)
        int_field(net, "connect_timeout_secs").try { |v| self.connect_timeout_secs = {v, 1}.max }
        int_field(net, "io_timeout_secs").try { |v| self.io_timeout_secs = {v, 1}.max }
        int_field(net, "capture_max_mib").try { |v| self.capture_max_mib = v.clamp(1, MAX_CAPTURE_MAX_MIB) }
        parse_tls_passthrough(net)
        net["http2"]?.try(&.as_s?).try { |v| self.http2 = v if HTTP2_MODES.includes?(v) }
        self.strip_alt_svc = load_bool(net, "strip_alt_svc", strip_alt_svc?)
        self.strip_extended_connect = load_bool(net, "strip_extended_connect", strip_extended_connect?)
        self.strip_available_dictionary = load_bool(net, "strip_available_dictionary", strip_available_dictionary?)
      end
      self.theme = root["theme"]?.try(&.as_s?) || theme # validated against the known themes by Theme.apply
      self.mouse = load_bool(root, "mouse", mouse)
      root["mouse_drag"]?.try(&.as_s?).try { |v| self.mouse_drag = normalize_mouse_drag(v) }
      self.pretty_bodies_default = load_bool(root, "pretty_bodies", pretty_bodies_default)
      if ed = object_section(root, "editor")
        self.editor = ed["command"]?.try(&.as_s?) || editor
        self.editor_markdown = load_bool(ed, "markdown", editor_markdown)
      end
      parse_hooks(root["hooks"]?)
      apply_upstream_rules(root["upstream_rules"]?)
      self.outbound_tls = parse_outbound_tls(root["outbound_tls"]?)
      parse_retention(root["retention"]?)
      self.listeners = parse_listeners(root["listeners"]?)
      self.tab_prefs = parse_tab_prefs(root["tabs"]?)
      parse_subtab_sidebars(root["subtab_sidebars"]?)
      self.hostname_overrides = parse_hostname_overrides(root["hostname_overrides"]?)
      parse_env(root["env"]?)
      parse_user_agents(root["user_agents"]?)
      self.scan_rules = parse_scan_rules(root["scan_rules"]?)
      self.oast_providers = parse_oast_providers(root["oast_providers"]?)
      parse_hotkeys(root["hotkeys"]?)
      if cv = object_section(root, "decoder")
        self.decoder_chains = parse_decoder_chains(cv["chains"]?)
      end
      if rw = object_section(root, "rewriter")
        parse_rewriter(rw)
      end
      if cm = object_section(root, "colormarker")
        parse_colormarker(cm)
      end
      if sv = object_section(root, "saved_views")
        parse_saved_views(sv)
      end
      parse_mine_prefs(root["mine"]?)
      parse_fuzzer_prefs(root["fuzzer"]?)
      root["probe"]?.try(&.as_h?).try { |pr| parse_probe(pr) }
      parse_discover_prefs(root["discover"]?)
      parse_redaction(root["redaction"]?)
      parse_mcp(root["mcp"]?)
      parse_mcp_permissions(root["mcp_permissions"]?)
      parse_mcp_features(root["mcp_features"]?)
      parse_layout(root["layout"]?)
      parse_statusline(root["statusline"]?)
      parse_display(root["display"]?)
      parse_privacy(root["privacy"]?)
      parse_companion(root["companion"]?)
      parse_notifications(root["notifications"]?)
      parse_general(root["general"]?)
      parse_update(root["update"]?)
      Env.bump_highlight_rev
    end

    # Read the settings file; nil on missing/unreadable (a first run keeps defaults).
    private def self.load_raw : String?
      read_text
    rescue
      nil
    end

    # A settings document's text, for every reader of one. A leading UTF-8 BOM is dropped:
    # `JSON.parse` refuses U+FEFF, and Windows writes one (PowerShell 5.1's `-Encoding UTF8`,
    # Notepad's "UTF-8 with BOM"), which turned the whole file into a corrupt one.
    def self.read_text(file : String = path) : String
      File.read(file).lchop('\uFEFF')
    end

    # Re-read ONE top-level section from the file on disk into the class properties, and re-base
    # the merge on it — leaving every other section, including one this process has edited and
    # not yet saved, exactly as it is. A full `Settings.load` would clobber those, which is why
    # this exists rather than a reload of everything.
    #
    # This is what makes a GLOBAL rewriter/colormarker mutation safe against a peer process, and
    # it is not interchangeable with the merge in `merge_rule_section`. The merge reconciles the
    # two rule LISTS after the fact; only a fresh read can stop the id COLLISION, because those
    # two sections keep `next_rule_id` and the rules it numbers in one section — a process
    # minting from a counter it read minutes ago hands out an id a peer has already used, and a
    # project's `rewriter_overrides` / `colormarker_overrides` are keyed by exactly that id, in a
    # database this process may never open again. An id is not recoverable after the fact.
    #
    # Tolerant in the same direction as `load`: a missing, unreadable or unparseable file, or a
    # section that is not a JSON object, leaves memory exactly as it was and the mutation runs
    # against what this process already believed — the behaviour that shipped, never worse.
    #
    # NOT free when it actually folds: three JSON parses and a full re-serialization of the
    # settings, all of it on the calling fiber. Measured on the TUI's `data_version` tick, which
    # is where the two live callers sit — 1.9 ms at 10 global rules per section, 13 ms at 100,
    # 63 ms at 500. The tick runs ~1.3×/sec for as long as capture is committing flows, and 63 ms
    # of it is a visible stutter in a UI that is also drawing frames and taking keys.
    #
    # A repeat of the same bytes skips the fold. The file metadata cache below also skips the
    # read on ordinary ticks. A recently changed file still gets read, since a filesystem with
    # a coarse clock can give two same-length writes the same timestamp.
    #
    # Keyed by PATH as well as content: `$GORI_HOME` moves between spec examples (and between a
    # `--db` open and the picker), and two different homes whose settings.json happen to agree
    # byte for byte must not let one seed the other's cache.
    #
    # The cache is only written after a fold that reached the end, so a parse that bailed out
    # halfway is retried on the next tick rather than remembered as done.
    #
    # And the CALLER still owns its compiled view (`Rules#refresh`, `Colormarker#refresh`) —
    # including on the paths where the CRUD answers false, since a reload can have changed the
    # list even when the write did not commit, and including when this returns early: "the file
    # did not move" is not "your snapshot is current", because a project-scope rule lives in the
    # store and never touches this file.
    @@reloaded_from : Hash(String, {String, String}) = {} of String => {String, String}

    private record ReloadSignature, path : String, info : File::Info do
      def same_version?(other : self) : Bool
        path == other.path && info.same_file?(other.info) && info.size == other.info.size &&
          info.modification_time == other.info.modification_time
      end
    end

    # A stat on the render fiber instead of a blocking read for each of the three sections
    # polled under capture. File identity distinguishes replacements that preserve size and
    # mtime, such as restoring a saved copy of settings.json.
    @@reloaded_stat = {} of String => ReloadSignature

    private RACY_WINDOW = 2.seconds

    #
    # `absent` is what a PARSED file that lacks `key` means, for a section `serialize` omits when
    # it is empty (`user_agents`, and `vars` under `env`): there the absence IS the peer's answer
    # — "no global vars", "the built-in list" — and keeping memory would go on sending a deleted
    # token. Nil (the default) keeps memory, for sections that are always written once touched.
    # `object: false` admits a section that is not a JSON object (`user_agents` is an array).
    protected def self.reload_section(key : String, absent : JSON::Any? = nil, object : Bool = true,
                                      & : JSON::Any -> Nil) : Nil
      settings_path = path
      # An MCP-only install may have no settings.json. File.info? handles that without raising.
      return unless info = File.info?(settings_path)
      return if @@reloaded_stat[key]?.try(&.same_version?(ReloadSignature.new(settings_path, info)))

      raw, sig = File.open(settings_path, "r") do |file|
        # Read the identity from the same handle as the bytes. A peer may have replaced
        # the file between the path stat and this open.
        opened = ReloadSignature.new(settings_path, file.info)
        {file.gets_to_end.lchop('\uFEFF'), opened} # as `read_text`
      end
      here = {settings_path, raw}
      # Same bytes under a new stat (our own save): settle it.
      return settle_section(key, here, sig) if @@reloaded_from[key]? == here
      root = JSON.parse(raw).as_h?
      return unless root
      node = root[key]? || absent
      # A file that parsed and has nothing to fold for this key is settled too, so an install that
      # never writes the section (no global views, say) costs the next call a `stat`, not a parse.
      return settle_section(key, here, sig) unless node
      return if object && !node.as_h?
      yield node
      rebase_section(key)
      settle_section(key, here, sig)
    rescue
      nil
    end

    private def self.settle_section(key : String, here : {String, String},
                                    sig : ReloadSignature) : Nil
      @@reloaded_from[key] = here
      # A stamp too fresh to trust is not kept (git's "racily clean"): a filesystem with a coarse
      # clock, Windows' for one, stamps two same-length writes a few milliseconds apart alike,
      # so a peer's write right after this read would match it. Until the stamp ages, the
      # content check above decides.
      if sig.info.modification_time < Time.utc - RACY_WINDOW
        @@reloaded_stat[key] = sig
      else
        @@reloaded_stat.delete(key)
      end
    end

    # Forget what `reload_section` last folded, so the next call re-reads whatever the file says.
    #
    # For a caller that changed the class properties BEHIND the file — `load` re-reading
    # everything, and a spec that assigns `rewriter_rules=` directly. Without it the cache would
    # claim those bytes were already folded and skip a fold memory genuinely needs.
    #
    # Public rather than protected because the callers that need it most are outside this module:
    # a spec fixture that hands the globals back on the way out is mutating exactly the state the
    # cache is an assertion about, and it has no other way to say so.
    def self.forget_reloaded_sections : Nil
      @@reloaded_from.clear
      @@reloaded_stat.clear
    end

    # Re-base the merge on ONE section as it now stands in memory. Called by `reload_section`,
    # because the base's whole job is to answer "did THIS process change this section" and after
    # re-reading a section from disk the honest answer for it is no.
    #
    # Which matters for fidelity, not just tidiness: without it, the mutation that follows looks
    # like a wholesale rewrite of a list that mostly came from the peer, so every entry in it
    # wins the merge — and our re-serialization is LOSSY for anything the parse does not know
    # (a field a newer gori writes, a key a hand edit added). With the re-base those untouched
    # entries compare equal and disk's bytes are the ones kept.
    #
    # Our own SERIALIZATION of the section, never the raw bytes off disk — the invariant
    # `@@loaded_raw` documents at the top of this file, for the reason it gives there.
    private def self.rebase_section(key : String) : Nil
      base = @@loaded_raw
      return unless base
      base_h = JSON.parse(base).as_h?
      return unless base_h
      fresh = JSON.parse(serialize).as_h?
      return unless fresh
      if v = fresh[key]?
        base_h[key] = v
      else
        base_h.delete(key)
      end
      # Same builder settings as `serialize`, and assigning an existing key keeps its position,
      # so the base stays byte-comparable with a file this process wrote (`merge_with_disk`
      # short-circuits on `disk == base`).
      @@loaded_raw = JSON.build(indent: "  ") do |j|
        j.object { base_h.each { |bk, bv| j.field bk, bv } }
      end
    end

    # A settings file EXISTS but this process could not use it, so sections are sitting at their
    # factory defaults — meaning an export writes those defaults out under the operator's name.
    # Only meaningful after a `load`.
    #
    # Two ways in, and the PARTIAL one is the newer: a section that raised leaves everything
    # below it at defaults while `load_raw` and `load_root` both succeeded, so the file-shaped
    # test below answers false for it (see `@@load_partial`).
    #
    # Deliberately NOT `load_warning != nil`. That covers one of the other ways in: `load_root`'s
    # rescue (present but unparseable) sets the warning, but `load_raw`'s rescue above sets
    # nothing and swallows every READ failure — EACCES on a settings.json left root-owned by a
    # `sudo gori`, a `--config` pointing at a directory, a transient I/O error. A guard keyed on
    # the warning therefore misses exactly the cases that leave no trace at all, which is how
    # `gori settings import` still replaced a live config with defaults and reported success.
    def self.load_degraded? : Bool
      @@load_partial || @@load_corrupt || (@@loaded_raw.nil? && File.exists?(path))
    end

    # Why the last load fell back to defaults, or nil when it did not. Read by the TUI to
    # put it on the project picker; every headless surface has already had it on STDERR
    # (see load_root). Cleared by a load that parses, so it never outlives the problem.
    class_getter load_warning : String? = nil

    # Guards the warning LINE, not the state: Settings.load runs once per surface but many
    # times per process (~10 sites in cli.cr alone), and repeating the same warning down
    # the terminal for one bad file is noise.
    @@load_warning_emitted = false

    # Where that line goes. STDERR is safe on every surface — `gori mcp`'s purity invariant
    # is about STDOUT — but it is injectable rather than hardcoded so the suite can capture
    # and ASSERT the line instead of printing a scary "not valid JSON" into its own output
    # and leaving the emission itself untested. nil silences it.
    class_property warning_io : IO? = STDERR

    # Test seam: the once-per-process guard is what makes the line hard to assert, since
    # whichever example runs first spends it. Resetting is only meaningful for a suite
    # driving several corrupt files through one process.
    def self.reset_load_warning_guard : Nil
      @@load_warning_emitted = false
    end

    # Parse the settings JSON. On a PRESENT-but-unparseable file, preserve a recoverable
    # copy at "<path>.corrupt" FIRST — otherwise the next save() overwrites the file with
    # an all-defaults document (merge_with_disk gives up on an unparseable base), silently
    # and permanently losing the user's real settings. A save retries preservation
    # against the bytes then on disk before writing anything.
    #
    # And SAY SO. Falling back to defaults is not a quiet event for this file: it carries
    # the bind address, the upstream connection rules and the TLS pass-through list, so a
    # hand-edited comma can drop a pass-through host into the MITM path and look like
    # nothing happened. The .corrupt copy is a recovery route only for someone who already
    # knows to look for it. STDERR is safe on every surface — `gori mcp`'s purity invariant
    # is about STDOUT — and the TUI, which would lose it under the alt screen, reads
    # `load_warning` instead.
    private def self.load_root(raw : String, read_only : Bool) : JSON::Any?
      JSON.parse(raw)
    rescue
      # 0600 like the file it is a copy of — it carries the same secrets verbatim. Whether
      # it landed decides the wording: pointing at a copy that isn't there is worse than
      # not mentioning one (write_private returns Nil, so track it with a flag).
      kept = false
      unless read_only || raw.empty?
        begin
          keep_corrupt(raw)
          kept = true
        rescue
          # A later save retries before replacing the unreadable document.
        end
      end
      # The token GRAMMAR is recovered here rather than defaulted with everything else, and it is
      # recovered before the warning is built so the one line the operator sees can say whether it
      # was (see `recover_env_syntax_from_corrupt`). It cannot be a second `note_load_warning`:
      # that guard fires once per process, so a second call would replace the recorded text with
      # a sentence that no longer names the unparseable file — and emit nothing.
      grammar_note = recover_env_syntax_from_corrupt(raw)
      warning = String.build do |s|
        # The reason first: a toast or the picker's row cuts the line at its width, and the path
        # alone told nobody what was wrong.
        s << "settings.json is not valid JSON — using defaults for this run (#{path})"
        if kept
          s << "; your file is preserved at #{path}.corrupt"
        elsif !read_only && !raw.empty?
          s << "; could not back up the file to #{path}.corrupt — a save will retry first"
        end
        s << "; #{grammar_note}" if grammar_note
      end
      note_load_warning(warning)
      nil
    end

    private def self.keep_unmergeable(disk : String) : Nil
      return if disk.empty?
      keep_corrupt(disk)
      # `Log`, not `warning_io`: this runs mid-session, where stderr is under the TUI's screen.
      ::Log.warn { "settings: #{path} is not a settings object — kept at #{path}.corrupt" }
    rescue ex
      ::Log.warn { "settings: could not back up #{path} to #{path}.corrupt — original kept (#{ex.message})" }
      raise ex
    end

    # Record the reason and put it on the warning io at most once — shared with `load`'s rescue
    # so a PARTIAL read is announced on exactly the channel an unparseable file already was,
    # rather than being the one degraded outcome that says nothing.
    private def self.note_load_warning(warning : String) : Nil
      @@load_warning = warning
      return if @@load_warning_emitted
      @@load_warning_emitted = true
      @@warning_io.try(&.puts(warning))
    end

    private def self.normalize_os(raw : String?) : String
      down = raw.try(&.downcase)
      %w[darwin linux windows].includes?(down) ? down.not_nil! : "auto"
    end

    # Read a boolean field, keeping `current` when it's absent or non-bool. A plain
    # `|| current` would wrongly resurrect a stored `false` (false is falsy), so we
    # assign only when a real bool is present.
    private def self.load_bool(node : JSON::Any | Hash(String, JSON::Any), key : String, current : Bool) : Bool
      (v = node[key]?) && !(b = v.as_bool?).nil? ? b : current
    end

    # Persist the current values. Never raises into the caller (a failed write must
    # not crash the TUI); returns whether it succeeded.
    #
    # `factory_reset` is passed by `reset_to_factory` alone and only changes how the 3-way
    # merge treats a section this process did not have to touch — see `merge_with_disk`.
    # `only_if_missing` lets a skipped setup initialize a fresh file.
    def self.save(factory_reset : Bool = false, *, only_if_missing : Bool = false) : Bool
      return true if only_if_missing && File.file?(path)
      # The last load only got HALF this file in, so what is in memory is the operator's
      # sections down to the raise and factory defaults after it. Writing that back is the
      # #594 loss with a different door: the merge cannot recover a section it never read
      # (see `@@load_partial`), so refuse instead — reported like any other failed write,
      # which the callers already handle.
      #
      # A file that is there and could not be READ is the same refusal for a stronger reason:
      # NONE of it reached memory, and nothing was kept aside (the `.corrupt` copy is written
      # where a parse fails, not where a read does). In a directory the operator still owns —
      # a settings.json a `sudo gori` left root-owned — the rename below lands on top of a file
      # gori never opened. `reset_to_factory` asks the same question for the same reason.
      return false if save_blocked_by_load?
      Paths.ensure_dirs
      # With --config / $GORI_CONFIG the file can live outside GORI_HOME, whose directory
      # ensure_dirs above does not create. The temp+rename below would fail on a missing
      # parent, so make it first — but `tighten: false`, because that parent is a directory
      # the OPERATOR named and gori does not own (see Paths.ensure_dir). What actually
      # protects the env values and decoder sessions is the file's own 0600, below.
      Paths.ensure_dir(File.dirname(path), tighten: false)
      # The settings file itself gets renamed. Its stable sidecar covers the entire
      # read/merge/replace and is shared by symlink aliases of the same --config target.
      lock = SidecarFile.open("#{Paths.real_file(path)}.write.lock", "a", File::Permissions.new(0o600))
      begin
        return false unless OpenLock.acquire_exclusive(lock)
        # Another gori may have created the file while we were waiting for the lock.
        return true if only_if_missing && File.file?(path)
        save_locked(factory_reset)
      ensure
        lock.close
      end
    rescue
      false
    end

    def self.save_blocked_by_load? : Bool
      @@load_partial || @@load_unreadable
    end

    private def self.save_locked(factory_reset : Bool) : Bool
      # Durable write: a torn File.write (crash / two instances / disk-full) would leave a
      # half-written settings.json that load()'s blanket rescue silently resets to factory
      # defaults — losing theme, hotkeys, hostname overrides, tab prefs, decoder chains.
      # `DurableFile` stages to a randomly-named sibling and fsyncs before the rename, which
      # is what makes those three threats actually survivable: the fixed `"#{path}.tmp"` this
      # used to stage through was shared with every peer process, so "two instances" raced
      # on one temp file, and without the fsync the rename could still land ahead of the bytes.
      #
      # `mine` = THIS process's serialization of its OWN in-memory state. Base the next
      # merge on it, NOT on a re-read of the file we just wrote: that file also carries a
      # concurrent peer's values for sections WE didn't change (we merged them through). If
      # the base held a peer's value for an unchanged section, our next save would see
      # current != base for it and wrongly "win", silently clobbering the peer's edit back.
      # Basing on `mine` keeps "did I change this section?" honest, so an unchanged section
      # always yields to disk on every subsequent save.
      mine = serialize
      retained_preferences = {} of String => JSON::Any
      merged = merge_with_disk(mine, factory_reset, retained_preferences)
      write_private(path, merged)
      @@load_corrupt = false if @@load_corrupt && merged == mine
      @@loaded_raw = mine
      @@loaded_preferences = retained_preferences
      true
    end

    # Assign `list` to the list-valued section property `section` and `save`, putting the old
    # array back when the write did not commit. Every list mutator answers "did it commit", and
    # `save` refuses outright after a half load (`@@load_partial`) or on any transient failure,
    # so memory has to agree with that answer: a rule left live over a refused save keeps
    # matching (or painting) in every project, and the next unrelated save that does succeed
    # writes it to disk. These arrays are replaced wholesale, never mutated in place, so the old
    # reference IS the snapshot. A nil `list` (no row had that id) answers false and writes
    # nothing.
    private macro commit(section, list)
      if %list = {{ list }}
        %prev = {{ section.id }}
        self.{{ section.id }} = %list
        save || begin
          self.{{ section.id }} = %prev
          false
        end
      else
        false
      end
    end

    # `list` with the row whose `id` matches replaced by the block's answer, or nil when no row
    # does — a rule a peer deleted must not come back as an edit.
    private def self.replace_by_id(list, id, &)
      found = false
      out = list.map do |r|
        next r unless r.id == id
        found = true
        yield r
      end
      out if found
    end

    # `list` without the row whose `id` matches, or nil when no row does.
    private def self.remove_by_id(list, id)
      kept = list.reject { |r| r.id == id }
      kept unless kept.size == list.size
    end

    # `list` with the row `id` swapped one slot earlier (dir < 0) / later (dir > 0), or nil when
    # there is no such row, no slot that way, or the block refuses the pair.
    private def self.swap_adjacent(list, id, dir, &)
      i = list.index { |r| r.id == id }
      return unless i
      j = i + (dir < 0 ? -1 : 1)
      return if j < 0 || j >= list.size || yield(list[i], list[j])
      list.dup.swap(i, j)
    end

    # Durably replace the settings file, owner-only. Inside GORI_HOME the 0700 tree already
    # covers it, but `--config` can put this file anywhere — a shared checkout, /tmp, a home
    # directory at 0755 — and it carries `env` token VALUES and saved decoder sessions
    # (SECRET_SECTIONS below names both). `CLI.write_export` already does exactly this for
    # the EXPORTED copy; the live file holds the same secrets and was the one still landing
    # at the umask default.
    #
    # `inherit: false` because 0600 is DICTATED here rather than preserved: a copy found at
    # 0644 (an older gori wrote it under the umask) must be tightened on the way past, not
    # carried forward. `--config` is also why the symlink resolution inside `DurableFile`
    # matters here more than anywhere else — pointing gori at a path under a dotfiles repo
    # is the advertised way to use that flag, and a rename over the link would detach it on
    # the first save.
    private def self.write_private(dest : String, doc : String) : Nil
      DurableFile.write(dest, doc, perm: File::Permissions.new(0o600), inherit: false)
    end

    # The copy of an unreadable settings file. It holds that file's bytes verbatim, so in a
    # `--config` directory somebody else filled, a link under this name must not choose where they
    # land: `follow: false` replaces the link.
    private def self.keep_corrupt(raw : String) : Nil
      DurableFile.write("#{path}.corrupt", raw, perm: File::Permissions.new(0o600), inherit: false, follow: false)
    end

    # 3-way merge (base = what we loaded, mine = `current` serialization, theirs = the
    # file on disk now) over the top-level sections, so persisting one field doesn't
    # discard a concurrent writer's edit to an unrelated one: a section this process
    # left unchanged (mine == base) yields to disk; a section it changed wins.
    #
    # A few sections are merged one level DEEPER than that — see RULE_SECTION_LISTS.
    #
    # `factory_reset` turns the section-level rule off, and only a reset may pass it. The rule
    # asks "did I change this section?", and a factory reset is the one write for which that
    # question has no useful answer: it SPEAKS for every section, including the ones it had
    # nothing to change because they were already at their defaults. Left on, a section sitting
    # on disk in a spelling that parses to the factory default is absent from BOTH `mine` and
    # `base` (`serialize` omits a defaulted section), reads as "unchanged", and disk's block is
    # copied straight through the reset — which is how a `decoder.sessions` block full of
    # pasted tokens (a legacy key `serialize` never writes back) survived a reset that had just
    # told the operator it dropped their saved decoder chains. Same for any key gori does not
    # know: a fresh install has none, so a factory reset must not leave one behind.
    #
    # The rule LISTS keep their entry-by-entry merge either way — a reset racing a peer's
    # `create_rule` must still delete the rules it knew about without deleting the one it never
    # saw (see RULE_SECTION_LISTS).
    private def self.merge_with_disk(current : String, factory_reset : Bool,
                                     retained_preferences : Hash(String, JSON::Any)) : String
      base = @@loaded_raw
      return current unless base || @@load_corrupt
      disk = begin
        read_text
      rescue File::NotFoundError
        # A missing file has no changes to merge. Other read failures abort the save.
        return current
      end
      return current if disk == base # nobody else wrote since we loaded — nothing to merge
      cur_h = (JSON.parse(current).as_h? rescue nil)
      base_h = base.try { |b| JSON.parse(b).as_h? }
      disk_h = (JSON.parse(disk).as_h? rescue nil)
      # A file a peer or a hand edit (`gori settings --edit` validates nothing) left unparseable is
      # replaced by this write, so its bytes are set aside first, as `load_root` does at startup.
      unless disk_h
        keep_unmergeable(disk)
        return current
      end
      raise Error.new("could not merge settings without a baseline") unless cur_h && base_h
      keys = (cur_h.keys + disk_h.keys).uniq!
      JSON.build(indent: "  ") do |j|
        j.object do
          keys.each do |k|
            local = cur_h[k]?
            original = base_h[k]?
            next unless chosen = merge_section(k, local, original, disk_h[k]?, factory_reset)
            retain_preference_spellings(k, chosen, retained_preferences)
            j.field k, chosen
          end
        end
      end
    end

    private def self.merge_section(k : String, mine : JSON::Any?, base : JSON::Any?, disk : JSON::Any?,
                                   factory_reset : Bool) : JSON::Any?
      if lists = RULE_SECTION_LISTS[k]?
        counter = RULE_SECTION_COUNTERS[k]?
        merged = merge_rule_section(mine, base, disk, lists, counter)
        # A reset keeps peer-added entries and their counter. Unknown library fields can
        # contain private data and must disappear just like unknown top-level sections.
        factory_reset ? reset_library_fields(merged, lists, counter) : merged
      elsif list = ENTRY_SECTIONS[k]?
        merge_entry_list(mine, base, disk, list)
      elsif factory_reset
        mine # what a fresh install would hold — nil drops the key entirely
      elsif k == "subtab_sidebars"
        merge_subtab_sidebars(mine, base, disk)
      elsif defaults = PREFERENCE_DEFAULTS[k]?
        merge_preferences(k, mine, base, disk, defaults)
      else
        pick_changed(mine, base, disk)
      end
    end

    # Keep only raw fields the last write left as it originally read them. Comparing
    # to the merged output prevents later resets from treating a new peer edit as ours.
    private def self.retain_preference_spellings(section, chosen, retained) : Nil
      return unless before = @@loaded_preferences[section]?.try(&.as_h?)
      return unless after = chosen.as_h?
      same = before.select { |key, value| after[key]? == value }
      retained[section] = JSON::Any.new(same) unless same.empty?
    end

    private def self.merge_preferences(section : String, mine : JSON::Any?, base : JSON::Any?,
                                       disk : JSON::Any?, defaults : Hash(String, JSON::Any)) : JSON::Any?
      return disk if mine == base
      return mine if disk == base
      disk_fields = disk.try(&.as_h?)
      return mine if disk && !disk_fields
      mine_fields = mine.try(&.as_h?) || defaults
      base_fields = base.try(&.as_h?) || defaults
      merged = disk_fields.try(&.dup) || {} of String => JSON::Any
      apply_preference_edits(section, mine, mine_fields, base_fields, merged)
      drop_default_preference_fields(section, merged, defaults) if mine.nil?
      JSON::Any.new(merged) unless merged.empty?
    end

    private def self.apply_preference_edits(section, mine, mine_fields, base_fields, merged) : Nil
      (mine_fields.keys | base_fields.keys).each do |key|
        next unless preference_changed?(section, key, mine_fields, base_fields)
        value = mine.try(&.as_h[key]?)
        if section == "hotkeys" && key == "bindings"
          value = merge_bindings(value, base_fields[key]?, merged[key]?)
        end
        if value
          merged[key] = value
        else
          merged.delete(key)
        end
      end
    end

    # A reset to the default-only panel drops known fields, including a raw spelling
    # that loaded as a default. Future fields and new peer values still belong to disk.
    private def self.drop_default_preference_fields(section, merged, defaults) : Nil
      loaded = @@loaded_preferences[section]?.try(&.as_h?)
      merged.reject! do |key, value|
        defaults.has_key?(key) && (defaults[key] == value || loaded.try(&.[key]?) == value)
      end
    end

    private def self.preference_changed?(section, key, mine, base) : Bool
      # The version and timestamp describe one check: a fresh observation of the same
      # version changes only its timestamp in memory, but still writes that version with it.
      if section == "update" && {"latest_seen", "checked_at"}.includes?(key)
        return mine["latest_seen"]? != base["latest_seen"]? || mine["checked_at"]? != base["checked_at"]?
      end
      mine[key]? != base[key]?
    end

    # The section-level rule, and the default for every key that is not a rule list: I changed
    # this section (mine != base) → mine wins; else take disk's, INCLUDING when disk no longer
    # has the key at all.
    #
    # That last clause is the whole point. A `disk || mine` fallback sat here, and it silently
    # undid a concurrent instance's DELETION: sections vanish from `serialize` the moment they
    # are emptied (`env`, `upstream_rules`, `outbound_tls`, `listeners`, `scan_rules`,
    # `oast_providers`, `hostname_overrides`, `tabs`, `hotkeys`, `decoder`, `fuzzer`, `retention`
    # at default, `mine`/`discover` unsaved — nearly every optional one), so "the operator
    # cleared their env vars in the other gori window" reached this line as an absent key, and
    # `|| mine` wrote our stale copy — token VALUES and all — straight back. Their EDITS merged
    # correctly the whole time; only their deletions came back, which is the harder failure to
    # notice.
    #
    # Dropping the fallback is the entire fix, because the remaining case it covered is already
    # handled: if disk lacks the key AND we did not change the section, then `mine == base`, so
    # either base had it (they deleted it → drop, correct) or nobody ever had it (`mine` is nil →
    # dropped anyway, same result).
    private def self.pick_changed(mine : JSON::Any?, base : JSON::Any?, disk : JSON::Any?) : JSON::Any?
      mine != base ? mine : disk
    end

    # One mergeable list inside a rule section: the key that holds it, how an entry's IDENTITY is
    # spelled in it, and whether the serializer OMITS the key when the list is empty (which is
    # what an ABSENT key has to mean — see `index_entries`).
    alias RuleList = NamedTuple(key: String, identity: Symbol, optional: Bool)

    # The sections that CANNOT be merged as a unit, and the lists inside them reconciled entry
    # by entry instead.
    #
    # Unlike scalar preferences, `rewriter`, `colormarker` and `saved_views` group entries by id —
    # each holds a whole LIST plus the id counter that numbers it in ONE section, so two
    # processes each adding an entry have both "changed the section" and the section-level rule
    # threw one of the two entries away. Both had also minted from the same counter, so the
    # survivors could share an id — and a project's `rewriter_overrides` /
    # `colormarker_overrides` / `history_view` are keyed by exactly that id (`reload_section` is
    # the half of the fix that stops the collision; this half stops the loss). A project's
    # DB-scoped rows need none of this: SQLite gives them a real transaction and its own id
    # sequence.
    RULE_SECTION_LISTS = {
      "rewriter" => [
        {key: "rules", identity: :id, optional: false},
      ],
      "colormarker" => [
        {key: "rules", identity: :id, optional: false},
        {key: "colors", identity: :color_name, optional: true},
      ],
      "saved_views" => [
        {key: "views", identity: :id, optional: false},
      ],
      # A chain library is many decisions too, and two windows each saving a chain had both
      # "changed the section". There is no counter: a chain's NAME is its identity, because
      # `save_chain` already replaces a same-named entry.
      "decoder" => [
        {key: "chains", identity: :name, optional: true},
      ],
    }

    # Top-level ARRAY sections of independent rows, merged entry by entry for the reason above.
    # Their ids are random strings, so there is no counter to merge and nothing is renumbered.
    ENTRY_SECTIONS = {
      "scan_rules"     => {key: "scan_rules", identity: :string_id, optional: true},
      "oast_providers" => {key: "oast_providers", identity: :string_id, optional: true},
    }

    # The id counter each of those sections carries, merged by MAX rather than by who changed
    # it. Keyed BY SECTION rather than one shared literal: `saved_views` has no rules, and
    # writing a key named `next_rule_id` into it to satisfy a constant would be a lie the next
    # reader has to un-learn. The decoder library has no counter.
    RULE_SECTION_COUNTERS = {
      "rewriter"    => "next_rule_id",
      "colormarker" => "next_rule_id",
      "saved_views" => "next_view_id",
    }

    private def self.reset_library_fields(merged : JSON::Any?, lists : Array(RuleList), counter : String?) : JSON::Any?
      fields = merged.try(&.as_h?)
      return unless fields
      keys = lists.map(&.[:key])
      keys << counter if counter
      kept = fields.select(keys)
      JSON::Any.new(kept) unless kept.empty?
    end

    # Retired keys INSIDE a rule section, subtracted so a stale one is cleared by the next save:
    # nothing serializes it, so the key-by-key rule below would read it as "I did not change
    # this" and copy disk's block forward for good.
    #
    # One flat list rather than one per section: `presets` was only ever a `rewriter` key and
    # `sessions` a `decoder` one (pasted tokens, so it must not outlive a reset), and a name
    # retired from one of these sections is not a name another may start using.
    LEGACY_RULE_SECTION_KEYS = ["presets", "sessions"]

    # Merge one rule section key by key: its lists entry by entry, its counter by high-water
    # mark, anything else by the section-level rule.
    private def self.merge_rule_section(mine : JSON::Any?, base : JSON::Any?, disk : JSON::Any?,
                                        lists : Array(RuleList),
                                        counter_key : String?) : JSON::Any?
      mine_h = mine.try(&.as_h?)
      disk_h = disk.try(&.as_h?)
      # A section made of nothing but optional lists (`decoder`) is itself omitted when they are
      # all empty, so its absence is how "empty" is spelled. Read as unmergeable, deleting our
      # last chain would drop the one a peer saved meanwhile.
      all_optional = lists.all?(&.[:optional])
      if all_optional
        mine_h ||= {} of String => JSON::Any if mine.nil?
        disk_h ||= {} of String => JSON::Any if disk.nil?
      end
      # One side has no object here at all, so there is no second list to lose — and if disk's
      # is not an object, nothing about it can be trusted to be reconciled with.
      return pick_changed(mine, base, disk) unless mine_h && disk_h
      base_h = base.try(&.as_h?) || {} of String => JSON::Any
      merged = {} of String => JSON::Any
      keys = (mine_h.keys + disk_h.keys).uniq! - LEGACY_RULE_SECTION_KEYS
      keys.each do |k|
        v = if list = lists.find { |l| l[:key] == k }
              merge_entry_list(mine_h[k]?, base_h[k]?, disk_h[k]?, list)
            elsif k == counter_key
              merge_counter(mine_h[k]?, disk_h[k]?)
            else
              pick_changed(mine_h[k]?, base_h[k]?, disk_h[k]?)
            end
        merged[k] = v if v
      end
      return nil if merged.empty? && all_optional
      JSON::Any.new(merged)
    end

    # The id counter is MONOTONIC and its ids are never reused, so it is the one field here where
    # neither side "wins": the answer is the larger. A peer that minted ids while we held an older
    # snapshot has advanced it, and taking our lower number forward would hand a live rule's id
    # to the next rule created — the very thing `rewriter_next_rule_id` exists to prevent. The
    # base plays no part: there is no edit to detect here, only a high-water mark.
    private def self.merge_counter(mine : JSON::Any?, disk : JSON::Any?) : JSON::Any?
      m = mine.try(&.as_i64?)
      d = disk.try(&.as_i64?)
      return mine || disk unless m && d
      JSON::Any.new({m, d}.max)
    end

    # Reconcile one list of identified entries. Every entry goes through `pick_changed`, the SAME
    # rule the top level applies to a whole section — nothing is being decided differently here,
    # it is being decided at the granularity of a rule instead of a library. Read against an
    # identity, that one expression is all four cases:
    #
    #   * in mine, not in base     → WE added it; ours.
    #   * in base, not in mine     → WE deleted it; it goes, even though disk still has it.
    #   * in neither mine nor base → the PEER added it; theirs, so an add of ours cannot eat it.
    #   * in mine and in base      → ours if we edited it (mine != base), else follow disk —
    #                                including disk having dropped it, which is the peer's delete.
    #
    # One consequence worth naming, because it reads as a surprise until it doesn't: a
    # `reset_to_factory` racing a peer's add clears every rule it KNEW about (they are all in the
    # base) and leaves that one. It is the third case, and the alternative is deleting a rule
    # this process has never seen on the strength of a snapshot taken before it existed.
    #
    # ORDER is meaning in both of these lists (rewriter apply order, colormarker first-match-wins
    # precedence), so it is merged too: if we REORDERED, ours leads and the peer's adds follow;
    # otherwise disk's order stands and our adds append to it, which is where `add` puts them.
    private def self.merge_entry_list(mine : JSON::Any?, base : JSON::Any?, disk : JSON::Any?,
                                      list : RuleList) : JSON::Any?
      mine_ix = index_entries(mine, list)
      disk_ix = index_entries(disk, list)
      return pick_changed(mine, base, disk) unless mine_ix && disk_ix
      # An absent list in the BASE always reads as empty, whatever the serializer does with an
      # empty one: the base is our own writing, so "no key" there means we had nothing to record,
      # never that the shape is unknown. Everything in both lists is then an add, which is exactly
      # right for a peer that created the section while we held a snapshot without it.
      base_ix = base.nil? ? ({} of String => JSON::Any) : index_entries(base, list)
      return pick_changed(mine, base, disk) unless base_ix
      kept = {} of String => JSON::Any
      (mine_ix.keys + disk_ix.keys).uniq!.each do |id|
        chosen = pick_changed(mine_ix[id]?, base_ix[id]?, disk_ix[id]?)
        kept[id] = chosen if chosen
      end
      mine_ids, base_ids, disk_ids = mine_ix.keys, base_ix.keys, disk_ix.keys
      # Compared over the ids the two lists SHARE, so our own add (always appended) is not read
      # as a reorder — it would make every add claim the peer's order as well as its own entry.
      order = if (mine_ids & base_ids) != (base_ids & mine_ids)
                mine_ids + (disk_ids - mine_ids)
              else
                disk_ids + (mine_ids - disk_ids)
              end
      merged = order.compact_map { |id| kept[id]? }
      # An emptied list goes the way the serializer would have written it, so a merge cannot
      # introduce a shape a plain save never produces: `colormarker.colors` is omitted when there
      # is nothing in it ("an install with rules but no customs should not start writing an empty
      # colors array it never had"), while `rules` is always written.
      return nil if merged.empty? && list[:optional]
      JSON::Any.new(merged)
    end

    # `list` as identity → entry, in list order, or nil when it cannot be merged entry by entry
    # and the section-level rule has to stand in.
    #
    # An entry gori itself did not write is what forces that fallback. `claim_id` RENUMBERS an
    # entry whose id is missing, non-positive, at the Int64 ceiling or already taken, so for such
    # a list our in-memory id is not the one on disk — and then "in base, absent from disk" would
    # read as the peer's delete when it is really the same rule under another number, and the
    # entry would be dropped from the operator's own file. Falling back is exactly the behaviour
    # that shipped before this merge existed, so it can only be as good as before, never worse.
    private def self.index_entries(entries : JSON::Any?, list : RuleList) : Hash(String, JSON::Any)?
      # An ABSENT key is an empty list where the serializer omits an empty one:
      # `colormarker.colors` is written only when there is a colour to write, so "no key" is how
      # "no colours" is spelled, and reading it as unmergeable would drop a peer's new colour
      # along with the last one of ours. `rules` is written whenever its section is, so ITS
      # absence means something else wrote this section — a hand edit — and the in-memory list
      # came from a repair `pick_changed` has to carry through whole.
      return ({} of String => JSON::Any) if entries.nil? && list[:optional]
      arr = entries.try(&.as_a?)
      return nil unless arr
      by_id = {} of String => JSON::Any
      arr.each do |e|
        id = entry_identity(e, list[:identity])
        return nil unless id
        return nil if by_id.has_key?(id) # a duplicate is ambiguous by id, exactly as `claim_id` says
        by_id[id] = e
      end
      by_id
    end

    # How this entry is identified across the three documents, or nil when it is not in the form
    # the parse would keep VERBATIM — which is the same question `index_entries` needs answered,
    # so both normalisations below are the parser's own (`usable_id?`, `normalize_color_name`,
    # `normalize_hex`) rather than a second spelling of them here.
    # A decoder chain: `parse_decoder_chains` keeps a non-empty name with a string spec.
    private def self.chain_identity(o : Hash(String, JSON::Any)) : String?
      name = o["name"]?.try(&.as_s?)
      name && !name.empty? && o["spec"]?.try(&.as_s?) ? name : nil
    end

    private def self.entry_identity(entry : JSON::Any, identity : Symbol) : String?
      o = entry.as_h?
      return nil unless o
      case identity
      when :id
        id = o["id"]?.try(&.as_i64?)
        id && usable_id?(id) ? id.to_s : nil
      when :color_name
        # A custom colour's NAME is its identity (there is no numeric id), and both of its fields
        # are normalised on the way in, so an entry spelled any other way is one the parse would
        # rewrite or drop.
        name = o["name"]?.try(&.as_s?)
        hex = o["hex"]?.try(&.as_s?)
        return nil unless name && hex
        normalize_color_name(name) == name && normalize_hex(hex) == hex ? name : nil
      when :name      then chain_identity(o)
      when :string_id then o["id"]?.try(&.as_s?).presence
      end
    end

    # --- profiles: export / import a settings subset (`gori settings export|import`) -------
    #
    # The unit is the TOP-LEVEL JSON KEY, and the list of keys is derived from the current
    # serialization rather than hand-maintained: a new section becomes exportable the moment
    # it is written, with no second list to keep in step.
    #
    # Sections holding SECRETS or machine-local scratch, excluded from an export unless the
    # operator names them explicitly. `env` carries token VALUES; `decoder` now carries only
    # the named chain SPECS (the open sub-tabs moved to each project's store), but a spec can
    # still describe how an engagement's tokens are unwrapped — and the point of an export is
    # that it can be committed or shared, so it stays opt-in.
    # Note `upstream_rules` is deliberately NOT here — it stores only a username and an
    # environment-variable NAME, never a password (see settings/upstream_rules.cr).
    #
    # THIS LIST IS ONE AXIS, AND THERE ARE TWO. Every sentence above reasons about SECRECY —
    # what a profile would leak outward if it were committed or shared. Since #818 a section
    # can also carry an ARGV, and what that leaks is inward: importing it arms a command gori
    # forks with the receiving operator's privileges. `decoder` is on both axes and is here for
    # the first one only; `rewriter` and `scan_rules` are on the second and are deliberately
    # NOT here. The execution axis is `COMMAND_SECTIONS` below, and it is handled by REPORTING
    # rather than by exclusion — see `command_rules` for that argument in full. Adding an
    # exportable section means asking both questions, not this one.
    #
    # `oast_providers` is here for its `token`: a self-hosted interactsh server's auth token, the
    # credential `list_oast_providers` already redacts on the MCP door. A default export carried
    # it out at 0644 with no notice.
    SECRET_SECTIONS = ["env", "decoder", "oast_providers"]

    # Sections that can carry a COMMAND — the second axis. Every settings value gori hands to
    # `Process.new`/`Process.run` lives in one of these, and the list is what both ends of a
    # profile report from. `spec/settings/profile_commands_spec.cr` walks the tree's spawn
    # sites and fails when one is reachable from a section that is not here.
    #
    #   rewriter    a rule with `op: "pipe"`      — argv, no shell (`Gori::ProcessHook`, #818)
    #   scan_rules  an entry with `kind: "exec"`  — argv, no shell
    #   decoder     a `chains` spec with `exec:`  — argv, no shell
    #   statusline  `command`                     — /bin/sh -c, on a TIMER (see below)
    #   editor      `command`                     — argv, on `--edit` / the TUI's ^E
    #
    # The last two were the hole this list was nearly shipped with, and `statusline` is the
    # sharpest thing on it: it is a FULL SHELL rather than ProcessHook's no-shell exec, it
    # carries its own `enabled` in the same section so it self-arms, and it fires on an
    # interval with no proxied traffic needed. Scoping this to "the #818 hook seams" would
    # have gated the three guarded shapes and waved through the unguarded one.
    #
    # NOT an exclusion list: `gori settings sections` marks these, `gori settings export`
    # counts what it wrote, and `gori settings import` lists them and refuses without
    # `--allow-commands`.
    COMMAND_SECTIONS = ["rewriter", "scan_rules", "decoder", "statusline", "editor"]

    # Every top-level key gori KNOWS, whether or not this install currently has a value for one.
    #
    # `document_keys` cannot answer that question and must not be used to: it is derived from
    # `serialize`, and every optional section's `serialize_*` omits itself at its factory
    # default. Using it as the VALIDITY oracle made a section's NAME valid or invalid depending
    # on the machine — `gori settings export --sections network,scan_rules` (verbatim the
    # example in docs/reference/cli.md) aborted with "unknown section(s): scan_rules" on any
    # install where scan_rules was untouched, and `gori settings import` reported a perfectly
    # well-known section as "unrecognised … ignored" and then applied it anyway. The `env` case
    # was the sharp one: on a fresh config `env` is empty, so importing a profile carrying
    # `env` printed "ignored: env" / "imported 0 section(s)" while writing the token VALUES to
    # disk — the tool telling the operator a credential section had been ignored when it had not.
    #
    # Hand-maintained, deliberately: this is the set of keys the `serialize` dispatcher at the
    # bottom of this file can emit and `apply_sections` can read, and no runtime expression
    # produces it without a fully-populated settings object. Add a section → add its key here.
    # The `document_keys - SECTION_KEYS` guard in spec/settings/profile_spec.cr catches a
    # rename, and catches an addition as soon as any example populates the new section.
    SECTION_KEYS = %w[
      theme mouse mouse_drag pretty_bodies layout statusline display privacy companion notifications general update
      network upstream_rules outbound_tls retention listeners editor tabs subtab_sidebars hostname_overrides
      env scan_rules oast_providers hotkeys mine fuzzer probe discover decoder rewriter
      hooks colormarker saved_views redaction mcp mcp_permissions mcp_features user_agents
    ]

    # Every top-level key the current settings would write — i.e. which sections this install
    # actually has a value for. NOT the list of valid names (see SECTION_KEYS): a section
    # sitting at its factory default is absent from here on purpose.
    def self.document_keys : Array(String)
      serialized_keys(serialize)
    end

    # Only the immediate listing may use the snapshot just built by load.
    # A missing grammar can trigger a migration after that snapshot, and
    # callers of document_keys may already have edited the live settings.
    def self.load_document_keys : Array(String)
      load
      base = @@loaded_raw
      return document_keys unless base && env_syntax_origin.stated? && !load_degraded?
      serialized_keys(base)
    end

    private def self.serialized_keys(document : String) : Array(String)
      keys = [] of String
      pull = JSON::PullParser.new(document)
      pull.read_object do |key|
        keys << key
        pull.skip
      end
      keys
    end

    # The current settings as a JSON document. `only` narrows it to those keys (an unknown key
    # is simply absent — the caller validates and reports). With `only` nil, everything except
    # SECRET_SECTIONS is written; naming a secret section explicitly IS the consent to include
    # it, so no separate flag is needed to leak one by accident.
    # The secret-bearing sections `export_document(only)` would actually emit — the caller
    # named them AND this install has something in them. Drives the export file's 0600 and the
    # notice that names it, so neither fires on an `env`-named export of an empty env block
    # (which would train the operator to ignore the notice on the export that matters).
    # Returns the sections rather than a Bool so the notice can name what is in the file
    # instead of reciting SECRET_SECTIONS at the operator.
    # `env` counts only when it actually holds VARS. A namespaced install with no env var writes
    # an `env` section carrying nothing but `{"syntax": "namespaced"}` — a grammar, not a
    # credential — and firing the "this file holds secrets" notice over it is how an operator
    # learns to ignore the notice on the export that matters.
    def self.exported_secret_sections(only : Array(String)? = nil) : Array(String)
      return [] of String unless list = only
      present = JSON.parse(serialize).as_h.keys
      SECRET_SECTIONS.select do |s|
        next false unless list.includes?(s) && present.includes?(s)
        case s
        when "env"            then !env_vars.empty?
        when "oast_providers" then oast_providers.any?(&.token.presence)
        else                       true
        end
      end
    end

    def self.export_document(only : Array(String)? = nil) : String
      doc = JSON.parse(serialize).as_h
      keep = only || (doc.keys - SECRET_SECTIONS)
      JSON.build(indent: "  ") do |j|
        j.object do
          # `strip_install_local` on the way OUT as well as on the way in: an exported profile carries
          # no token grammar at all. `serialize` always writes the key now (absence means "predates
          # namespaces", so a grammar has to be stated), and a profile that named one would decide
          # how the IMPORTING install reads the tokens already stored in its own projects — the one
          # thing an import is not allowed to do (see `report_env_syntax_change`).
          #
          # A section the strip leaves EMPTY is omitted, and that is not tidiness. `serialize_env`
          # always writes `syntax`, so a var-less install's whole `env` section is the grammar —
          # and exporting `{"env": {}}` shipped a profile that SAYS nothing about env and, on the
          # importing side, was read as a section present with no vars. Nothing here may be a
          # sentence about the importer's own token values.
          doc.each do |k, v|
            next unless keep.includes?(k)
            stripped = strip_install_local(k, v)
            next if INSTALL_LOCAL_KEYS.has_key?(k) && (h = stripped.as_h?) && h.empty?
            j.field k, stripped
          end
        end
      end
    end

    # One thing inside a PROFILE that runs an external command (#842).
    #
    # Flat and section-agnostic on purpose. Five shapes can carry a command — a Match&Replace
    # `pipe` op, a Probe `exec` scan rule, a Decoder `exec:` chain step, the statusline's
    # `command`, the editor's `command` — and the operator at the receiving end needs the same
    # four facts about each: where it lands, how it runs, what it is called, and the command
    # itself. The surfaces render this; they do not each re-derive it.
    record CommandEntry,
      section : String, # the top-level key it lands under — also what `--sections` selects on
      kind : String,    # HOW it runs: "pipe" | "exec" (argv, no shell) | "sh -c" (a shell) | LOCAL_READ_KINDS
      name : String,    # the rule's label, or the field name for a scalar section
      command : String, # the command, VERBATIM as the profile spells it (`$KEY` unexpanded)
      enabled : Bool do # false = carried, but inert until someone arms it
      # False for an entry that runs nothing but reads this machine for the profile — see
      # LOCAL_READ_KINDS. It rides the same gate; only the wording names it differently.
      def runs? : Bool
        !LOCAL_READ_KINDS.includes?(kind)
      end
    end

    # Two shapes run no command but are the same trust decision, so they ride the same gate:
    #
    #   env   an `upstream_rules` entry's `password_env` — gori reads that variable from THIS
    #         machine and sends it as `Proxy-Authorization` to the proxy the profile names;
    #         or a `rewriter` rule whose replacement names an `$ENV` or `$BIND` token, which
    #         writes a value stored on this machine into traffic for a host the profile names
    #   file  a `rewriter` short-circuit with a `body_file` — it serves a local file (or, with
    #         `respond: dir`, a whole directory) to any page on the matched host. A project
    #         archive imports these disabled for the same reason (`disabled_body_file_stubs`).
    LOCAL_READ_KINDS = {"env", "file"}

    # Every command-carrying entry in `root`, over the sections `only` selects (nil = every one
    # present in the document).
    #
    # ONE reader for both doors. `export` runs it over the document it is about to write and
    # `import` over the document it is about to apply, so the count an operator sees when they
    # ship a profile is the count the next operator sees when they receive it. #818 built this
    # alarm and wired it to one door — a PEER's `pipe` rule (`PeerNotices`, `RuleSetChange`) —
    # on the argument that adopting one means this process will fork and exec a command with
    # the operator's privileges and none of that is visible in any pane. Every word of that
    # applies to an imported profile; this is the second door.
    #
    # Built on the SAME tolerant parsers `apply_sections` uses, never on a walk of the raw
    # JSON. An entry those parsers DROP (a rewriter rule with no pattern, a header op on a body
    # part, a scan rule with no title) never reaches the settings and must not be reported as
    # armed; an entry they CLAMP (`"op": "PIPE"`, `"op": "nonsense"`) has to be reported the
    # way the import will read it rather than the way the file spells it. A hand-rolled walk
    # would be a second description of the parse, free to drift from it — and the drift would
    # be silent in the direction that matters.
    #
    # A command that could never RUN is not reported: an empty argv is refused by
    # `Rules.pipe_argv_error` and fails a Decoder step with "no command", so counting one
    # toward the import refusal would block an import over an entry that arms nothing.
    #
    # WHY THIS REPORTS RATHER THAN EXCLUDES, i.e. why these sections are not in
    # SECRET_SECTIONS. Secrecy is a property of a SECTION: `env` holds token values however it
    # is filled in, so a section-granular default-off is the right shape for it. Execution is a
    # property of a VALUE. A `rewriter` section is usually a handful of ordinary header
    # rewrites and an `editor` is usually `nvim`, so excluding those sections would drop them
    # from every profile that has no hook in it at all in order to catch the one that does —
    # and drop them with no message, since `export_document` says nothing about what it omits.
    # A profile that quietly loses what it was made to carry is its own failure. So the section
    # ships whole, and both ends say what is in it.
    def self.command_entries(root : JSON::Any, only : Array(String)? = nil) : Array(CommandEntry)
      acc = [] of CommandEntry
      if doc = root.as_h?
        (COMMAND_SECTIONS + ["upstream_rules"]).each do |section|
          next unless only.nil? || only.includes?(section)
          next unless node = doc[section]?
          case section
          when "upstream_rules" then upstream_password_entries(node, acc)
          when "rewriter"       then rewriter_command_entries(node, acc)
          when "scan_rules"     then scan_command_entries(node, acc)
          when "decoder"        then decoder_command_entries(node, acc)
          when "statusline"     then statusline_command_entries(node, acc)
          when "editor"         then editor_command_entries(node, acc)
          end
        end
      end
      acc
    end

    # `rewriter`: a node of the wrong SHAPE is skipped rather than parsed, and that is not pedantry:
    # `parse_rewriter_rules` answers a non-array with THIS INSTALL'S current global rules, so
    # handing it one would report the operator's own hooks as though the profile carried them —
    # and, at the import gate, refuse an import over rules that are already on disk.
    private def self.rewriter_command_entries(node : JSON::Any, acc : Array(CommandEntry)) : Nil
      return unless node.as_h?
      raw = node["rules"]?
      return unless raw && raw.as_a?
      parse_rewriter_rules(raw).each do |r|
        cmd = r.command.presence
        acc << CommandEntry.new("rewriter", r.op, r.name, cmd, r.enabled) if cmd
        if Store::RuleOp.from_label?(r.op) == Store::RuleOp::ShortCircuit && !r.body_file.empty?
          acc << CommandEntry.new("rewriter", "file", r.name, r.body_file, r.enabled)
        end
        next if cmd # its command, tokens included, is already the row above
        # Read in THIS install's grammar, which an import never changes. `$GEN` holds nothing.
        tokens = Env.token_refs(r.replacement).reject(&.ns.gen?).map { |ref| Env.spell(ref) }.uniq!
        unless tokens.empty?
          acc << CommandEntry.new("rewriter", "env", r.name, "#{tokens.join(" ")} → #{r.host.presence || "every host"}", r.enabled)
        end
      end
    end

    # What a profile's `network` section and `listeners` would open on this machine, one phrase
    # each. Not gated like `command_entries`: a team profile pins these on purpose, and the
    # summary names only the section.
    def self.import_exposures(root : JSON::Any, applicable : Array(String)) : Array(String)
      found = [] of String
      network_exposures(root, found) if applicable.includes?("network")
      listener_exposures(root, found) if applicable.includes?("listeners")
      found
    end

    private def self.network_exposures(root : JSON::Any, found : Array(String)) : Nil
      net = object_section(root, "network") || return
      found << "stops verifying upstream TLS certificates" if verify_upstream? && !load_bool(net, "verify_upstream", true)
      found << "stops verifying the upstream proxy's certificate" if !upstream_proxy_insecure? && load_bool(net, "upstream_proxy_insecure", false)
      net["upstream_proxy"]?.try(&.as_s?).try { |proxy| proxy_exposure(proxy, found) }
      host = net["bind_host"]?.try(&.as_s?)
      found << "opens the proxy to the network on #{host}" if host && host != bind_host && !loopback_bind?(host)
    end

    private def self.proxy_exposure(proxy : String, found : Array(String)) : Nil
      return if proxy == upstream_proxy
      fields = upstream_proxy_fields(proxy) || return
      found << "sends upstream traffic through #{fields[0]}://#{fields[1]}:#{fields[2]}" unless fields[1].empty?
    end

    private def self.listener_exposures(root : JSON::Any, found : Array(String)) : Nil
      arr = root["listeners"]?.try(&.as_a?) || return
      listeners_from(arr).each do |l|
        found << "opens a listener to the network on #{l.host}:#{l.port}" unless loopback_bind?(l.host) || listeners.includes?(l)
      end
    end

    # `upstream_rules`: one entry per rule naming a `password_env` (see LOCAL_READ_KINDS). A
    # rule has no enabled flag — it routes the moment it lands.
    private def self.upstream_password_entries(node : JSON::Any, acc : Array(CommandEntry)) : Nil
      parse_upstream_rules(node)[0].try &.each do |r|
        next if r.password_env.empty?
        acc << CommandEntry.new("upstream_rules", "env", r.host, "#{r.password_env} → #{r.addr}", true)
      end
    end

    # `scan_rules`: the section IS the array — there is no wrapper object.
    private def self.scan_command_entries(node : JSON::Any, acc : Array(CommandEntry)) : Nil
      return unless node.as_a?
      parse_scan_rules(node).each do |r|
        cmd = r.command.presence
        acc << CommandEntry.new("scan_rules", r.kind, r.title, cmd, r.enabled) if cmd
      end
    end

    # `decoder`: one entry per `exec:` STEP, named by the chain that holds it.
    #
    # Only the steps a spec spells out directly. A chain that reaches a command through ANOTHER
    # saved chain (`myenc > url-encode`) adds no command this listing does not already carry —
    # `decoder.chains` replaces the library wholesale, so the chain it calls is in this same
    # profile and is reported on its own line. `Decoder.chain_runs_commands?` is the predicate
    # for the other question ("may I run this spec at all"), which does need the registry.
    #
    # `enabled: true` for every one: a saved chain has no enabled flag — it is callable by name
    # the moment it lands.
    private def self.decoder_command_entries(node : JSON::Any, acc : Array(CommandEntry)) : Nil
      return unless node.as_h?
      chains = node["chains"]?
      return unless chains && chains.as_a?
      parse_decoder_chains(chains).each do |(name, spec)|
        # `.scrub` BEFORE the split, because the split is a PCRE2 regex and this string came
        # out of someone else's file. Crystal's JSON parser rejects a lone surrogate but passes
        # a raw `0xff` through untouched, so an otherwise-valid profile could put a byte in a
        # chain spec that made `parse_spec` raise `ArgumentError` — out of a CLI that rescues
        # only `Gori::Error`, i.e. a Crystal backtrace at the operator instead of the listing
        # they ran the command for, and no gate at all. Every section parse that runs a regex
        # over a file string guards it the same way (env keys, upstream hosts, ALPN lists).
        Decoder.parse_spec(spec.scrub).each do |token|
          argv = Decoder.exec_spec(token).try(&.presence)
          # "exec", i.e. `Decoder::EXEC_PREFIX` without the colon that makes it a marker: the
          # `kind` column is a vocabulary the operator reads, and within `decoder` there is
          # only one thing it can mean.
          acc << CommandEntry.new("decoder", "exec", name, argv, true) if argv
        end
      end
    end

    # `statusline`: the sharpest entry on the list, and the reason `kind` names the mechanism
    # rather than the section.
    #
    # `Tui::Statusline.run` spawns `/bin/sh -c <command>` — a FULL SHELL, not `ProcessHook`'s
    # argv exec — every `interval` seconds, with no proxied traffic needed to trigger it. The
    # section carries its own `enabled`, so a profile arms it without touching anything else.
    #
    # ENABLED is only false when the profile SAYS so. `parse_statusline` reads an absent
    # `enabled` as "keep the current value", so whether a hand-written profile that omits it
    # ends up live depends on the receiving install — and for a shell on a timer the honest
    # default is to leave the row unmarked rather than to promise it is inert. An export always
    # writes the key (`serialize_statusline`), so this only bites on a hand-written profile.
    private def self.statusline_command_entries(node : JSON::Any, acc : Array(CommandEntry)) : Nil
      return unless o = node.as_h?
      cmd = o["command"]?.try(&.as_s?).try(&.presence)
      return unless cmd
      acc << CommandEntry.new("statusline", "sh -c", "command", cmd,
        o["enabled"]?.try(&.as_bool?) != false)
    end

    # `editor`: `Settings.editor_command` splits this into argv for `ExternalEditor.run` — from
    # `gori settings --edit` and from the TUI's ^E — so an imported value silently redefines
    # what "my editor" means.
    #
    # Only a NON-EMPTY one. `serialize_editor` writes the section unconditionally, so every
    # profile ever exported carries an `editor` block; reporting the empty default would put a
    # note on every export and a flag on every import, which is how a loud line stops being
    # read. Empty means gori falls through to `$VISUAL`/`$EDITOR`/`vi` — the receiving
    # operator's own environment, not the profile's.
    private def self.editor_command_entries(node : JSON::Any, acc : Array(CommandEntry)) : Nil
      return unless o = node.as_h?
      cmd = o["command"]?.try(&.as_s?).try(&.presence)
      acc << CommandEntry.new("editor", "exec", "command", cmd, true) if cmd
    end

    # What `import_document` would do with `raw`, as three lists: the sections it would APPLY
    # (selected ∩ recognised), the subset of those whose value differs from the current
    # settings, and the keys gori does not recognise. `--dry-run` prints this before anything
    # is written.
    #
    # The first list exists because the caller must be able to report the SAME set the real run
    # reports. Printing only the differing subset made `--dry-run` and the actual import
    # disagree on the count for identical input — "would apply 1 section(s)", then "imported 6"
    # — and the count is the one thing `--dry-run` is run to learn.
    #
    # "Recognised" is decided by SECTION_KEYS, not by `document_keys` — see SECTION_KEYS for
    # what using the latter cost. An unrecognised key is reported and then genuinely skipped by
    # `import_document`, so the two halves of this tuple no longer overlap.
    #
    # The first half is an OVER-approximation, and the caller's wording ("would apply") is
    # chosen to match: a section whose value differs wholesale is compared as a unit, but
    # `apply_sections` merges the object-of-scalars sections key by key, so a profile pinning
    # `network.upstream_proxy` to the value already in effect still shows up here. Erring this
    # way is the safe direction — a section listed here might turn out to be a no-op, but one
    # NOT listed is guaranteed to be, which is what "no changes" has to mean to be worth
    # anything. Narrowing it further would need per-section merge semantics restated here (they
    # differ: `network` preserves an omitted key, `hotkeys` and `env` reset one), i.e. a second
    # description of `apply_sections` that could silently drift out of step with it.
    def self.import_preview(raw : String, only : Array(String)? = nil) : {Array(String), Array(String), Array(String)}
      incoming = JSON.parse(raw).as_h
      current = JSON.parse(serialize).as_h
      selected = incoming.keys.select { |k| only.nil? || only.includes?(k) }
      applicable, unknown = selected.partition { |k| SECTION_KEYS.includes?(k) }
      {applicable, applicable.select { |k| current[k]? != incoming[k] }, unknown}
    end

    # Apply the selected sections of `raw` to the live settings and persist. Returns the keys
    # applied.
    #
    # WHAT "SECTION" MEANS HERE, precisely — this was documented as a whole-section REPLACE,
    # which is only true of the table-shaped sections:
    #
    #   * A section ABSENT from the profile (or not selected) is untouched. This is the real
    #     guarantee, and the one an operator is choosing between when they pass --sections.
    #   * A LIST/TABLE section present in the profile replaces wholesale — upstream_rules,
    #     outbound_tls, listeners, scan_rules, hostname_overrides, tabs, … A profile carrying
    #     `"upstream_rules": []` therefore clears the table, which is how "no rules" is said.
    #   * An OBJECT-of-scalars section (network, editor, probe) applies KEY BY KEY: a key the
    #     profile omits keeps its current value. That is deliberate — a team profile pinning
    #     `network.upstream_proxy` must not also reset everyone's bind_port to the factory
    #     default it never mentioned — but it does mean such a section is merged, not replaced.
    #
    # The second consequence to know: `export_document` omits a section sitting at its factory
    # default (serialize_* skip it), so exporting from a machine where a value is default and
    # importing onto one where it is not will NOT reset it. A profile is a set of values to
    # apply, not a snapshot of a whole configuration.
    #
    # Reuses `apply_sections`, the same reader `load` uses, so every section's tolerant parse
    # (unknown enum → safe fallback, junk entry dropped) applies here identically. Persisting
    # goes through `save`, NOT a raw write: that keeps the atomic temp+rename and the 3-way
    # merge, so an import cannot clobber a concurrent instance's edit to a section it did not
    # touch.
    # A key gori does not recognise is dropped here rather than passed through to
    # `apply_sections` (which would ignore it anyway) — so the "unrecognised section(s) ignored"
    # `import_preview` reports is TRUE. The caller printed a summary derived by subtracting one
    # list from the other, which was wrong in both directions once `document_keys` decided what
    # "recognised" meant.
    #
    # Returns the sections HANDED to `apply_sections`, which is not quite the same as the ones
    # that took effect: the per-section parsers are tolerant by design, so a section whose value
    # is the wrong shape (`"editor": "nvim"` — the #594 guard) is a no-op and still appears here.
    # Narrowing this to "actually changed something" is not available cheaply: re-serializing
    # around the apply cannot tell a rejected section from one imported with the value already
    # in effect, and would report the second as skipped.
    def self.upstream_import_refusal(err : String) : String
      "#{err.lchop("settings: ")} in the profile — nothing was imported; fix the profile, or " \
      "leave the section out with --sections"
    end

    def self.import_document(raw : String, only : Array(String)? = nil) : Array(String)
      selected = apply_import(JSON.parse(raw).as_h, only)
      # `save` REPORTS failure rather than raising, because a failed write must not crash the
      # TUI. Discarding that here meant a full disk, a read-only filesystem or an unwritable
      # config directory printed "imported N section(s)" and exited 0 with nothing persisted —
      # the silent-success shape `gori settings` was just fixed to stop producing elsewhere.
      # There is no TUI on this path; Gori::Error is the CLI's expected-error type and CLI.run
      # turns it into a clean abort.
      unless save
        raise Error.new("settings were applied in memory but could not be written to #{path}")
      end
      selected
    end

    # Common to the preview and the writer. This updates process settings, but never saves.
    private def self.apply_import(incoming : Hash(String, JSON::Any), only : Array(String)?) : Array(String)
      selected = incoming.keys.select do |k|
        (only.nil? || only.includes?(k)) && SECTION_KEYS.includes?(k)
      end
      filtered = JSON.build { |j| j.object { selected.each { |k| j.field k, strip_install_local(k, incoming[k]) } } }
      counters = {rewriter_next_rule_id, colormarker_next_rule_id, saved_views_next_id}
      locals = {rewriter_rules, colormarker_rules, saved_views}
      # A malformed upstream declaration is FAIL-CLOSED on load: the parse drops the entry and
      # keeps an error that refuses every route, because a proxy the operator declared must
      # never quietly turn into DIRECT. That error lives in memory only, so an import that
      # carried one wrote the table WITHOUT the bad entry and the next start routed its hosts
      # direct. Refused here instead, before anything is applied or written.
      if err = upstream_import_error(JSON::Any.new(incoming), selected)
        raise Error.new(upstream_import_refusal(err))
      end
      apply_sections(JSON.parse(filtered))
      renumber_imported_ids(incoming, selected, counters, locals)
      selected
    end

    # Give every global rule, colour rule and saved view a profile brought in a FRESH id from this
    # install's own counter, and never let that counter go backwards.
    #
    # Those ids are the keys of per-project state in databases this process may never open again
    # (`rewriter_overrides`, `colormarker_overrides`, `history_view`), which is why each counter is
    # monotonic and an id is never reused (see `rewriter_next_rule_id`). A profile's ids are
    # another install's numbering: adopted as written, an imported rule inherited whatever a
    # project had once said about the LOCAL rule of that number — an imported `pipe` hook listed
    # `[disabled]` came up live in a project that had enabled a deleted rule #1. And the parse
    # recomputes each counter from the imported ids, so a profile could also pull it back over
    # ids already handed out here (or push it to the Int64 ceiling, where ids collide).
    #
    # Only a list the profile actually CARRIES is renumbered: a section without one keeps the
    # current list (the parse's tolerant default), and those ids are already this install's.
    #
    # And an entry IDENTICAL to one this install holds under the same id keeps it — that is this
    # install's own rule coming back (a profile re-imported where it was exported), and
    # renumbering it would orphan exactly the per-project state the counters exist to protect.
    # Fresh ids start at the local counter, above every id ever handed out here, so a kept id and
    # a fresh one cannot meet.
    private def self.renumber_imported_ids(incoming : Hash(String, JSON::Any), selected : Array(String),
                                           before : {Int64, Int64, Int64},
                                           locals : {Array(RewriterRule), Array(ColormarkerRule), Array(SavedView)}) : Nil
      rw_next, cm_next, sv_next = before
      # The parse recomputed each counter from the ids now in the list; renumbering makes that
      # number meaningless, and without a list it can only be below what this install handed out.
      if imported_list?(incoming, selected, "rewriter", "rules", "presets")
        rules, nxt = renumber(rewriter_rules, locals[0], rw_next)
        self.rewriter_rules = rules
        self.rewriter_next_rule_id = nxt
      else
        self.rewriter_next_rule_id = {rewriter_next_rule_id, rw_next}.max
      end
      if imported_list?(incoming, selected, "colormarker", "rules")
        marks, nxt = renumber(colormarker_rules, locals[1], cm_next)
        self.colormarker_rules = marks
        self.colormarker_next_rule_id = nxt
      else
        self.colormarker_next_rule_id = {colormarker_next_rule_id, cm_next}.max
      end
      if imported_list?(incoming, selected, "saved_views", "views")
        views, nxt = renumber(saved_views, locals[2], sv_next)
        self.saved_views = views
        self.saved_views_next_id = nxt
      else
        self.saved_views_next_id = {saved_views_next_id, sv_next}.max
      end
    end

    # `imported` with every entry not found verbatim in `local` given the next id from `start`,
    # plus the counter after the last one handed out.
    private def self.renumber(imported : Array(T), local : Array(T), start : Int64) : {Array(T), Int64} forall T
      n = start
      out = imported.map do |e|
        next e if local.includes?(e)
        e.copy_with(id: n).tap { n = next_id_after(n) }
      end
      {out, n}
    end

    private def self.imported_list?(incoming : Hash(String, JSON::Any), selected : Array(String),
                                    section : String, *keys : String) : Bool
      return false unless selected.includes?(section)
      node = incoming[section]?.try(&.as_h?)
      !!node && keys.any? { |k| node[k]?.try(&.as_a?) }
    end

    # An imported profile NEVER changes this install's token grammar.
    #
    # `env.syntax` is not a preference a profile may carry for someone else: it decides how the
    # tokens already written into THIS install's project databases — env var names, Repeater
    # drafts, rewrite-rule replacements, slot headers — are read, and nothing rewrites them. A
    # teammate's profile exported to share a var table (or a theme) therefore used to reinterpret
    # every token in every project of whoever imported it, in whichever direction their colleague
    # happened to run. The switch is a deliberate, local act: `gori settings env-syntax`, which is
    # what the import's STDERR note points at.
    #
    # Dropped from the DOCUMENT rather than restored after `apply_sections`, so nothing observes
    # the flipped value in between (`Settings.env_syntax=` bumps the highlight revision and
    # re-styles every open editor) and `save` cannot persist it.
    #
    # `Settings.load` from disk still honours the key: that file IS this install's own state.
    #
    # Two more keys have the same shape, so the strip is a table rather than one key:
    #
    #   * `env.prefix` is the other half of how a stored token is SPELLED — `$ENV.KEY` read with a
    #     `@@` prefix is plain text — so a profile carrying it stopped every token in every
    #     project from expanding, and said nothing.
    #   * `redaction.salt` keys every placeholder this install has already written into an
    #     export. Adopting a teammate's broke the correlation between yesterday's artifacts and
    #     today's, which is the one thing `reset_redaction` refuses to do — and the default
    #     export was handing the salt (a secret, see settings/redaction.cr) to whoever got the
    #     profile.
    #   * the id counters of the three rule lists are this install's numbering, and only ever
    #     move forward from what IT has handed out — see `renumber_imported_ids`.
    #   * `update`'s bookkeeping is this install's memory of what it checked and announced: an
    #     exporter's `notified_version` silenced the importer's "update available" notice.
    #   * `fuzzer.recent_wordlists` is this machine's history of absolute paths.
    INSTALL_LOCAL_KEYS = {
      "env"         => ["syntax", "prefix"],
      "redaction"   => ["salt"],
      "rewriter"    => ["next_rule_id"],
      "colormarker" => ["next_rule_id"],
      "saved_views" => ["next_view_id"],
      "update"      => ["notified_version", "latest_seen", "checked_at"],
      "fuzzer"      => ["recent_wordlists"],
    }

    private def self.strip_install_local(key : String, node : JSON::Any) : JSON::Any
      return node unless drop = INSTALL_LOCAL_KEYS[key]?
      h = node.as_h?
      return node unless h && drop.any? { |d| h.has_key?(d) }
      JSON::Any.new(h.reject(drop))
    end

    # Factory reset: every persisted setting back to the value a fresh install ships with,
    # then written to disk. The reverse of `serialize` — and deliberately built as its
    # mirror, one `reset_*` per `serialize_*` in the same order, because "what a factory
    # reset covers" and "what gets written" have to be the SAME list or the reset quietly
    # leaves a section behind. spec/settings/reset_spec.cr greps the two dispatchers below
    # and fails when they diverge.
    #
    # This drops operator DATA as well as preferences — global env var VALUES, the hostname
    # map, OAST provider tokens, saved decoder chains, rewriter/colormarker rules. That is
    # what a factory reset means here (every one of those lives in settings.json, and the
    # only alternative is a reset that lies about its scope), so the surfaces offering it
    # name them in the confirm.
    #
    # NOT covered, because `serialize` does not write them: project overrides
    # (`project_bind_*`, `project_env_vars`) and the `cli_*` invocation overlay. Those belong
    # to the open project and to this process's argv — a settings reset does not speak for
    # either, and clearing them would silently move a pinned listener.
    # What a factory reset actually achieved. Three outcomes, not two, because the two
    # failures are opposites and a caller has to tell them apart: `Refused` touched NOTHING
    # (so re-applying settings live, or saying "reset" at all, would be a lie), while
    # `Applied` cleared memory and only the write failed.
    enum ResetResult
      Saved   # in memory and on disk
      Applied # in memory; the write failed
      Refused # nothing touched at all
    end

    def self.reset_to_factory : ResetResult
      # `save` refuses outright when the last load only got half the file in
      # (see @@load_partial). Clearing memory first and only then discovering the write is
      # refused would leave the session running on defaults while the file still holds
      # everything — i.e. a "factory reset" that undoes itself at the next start. Ask before
      # the side effect, not after it.
      #
      # …and the same ask covers the OTHER way this session can be sitting on defaults over a
      # file that still holds everything: `load_raw`'s blanket rescue swallows every READ
      # failure — EACCES on a settings.json a `sudo gori` left root-owned, a `--config`
      # pointing at a directory, a transient I/O error — and leaves no trace at all. A reset
      # from there is not a reset: nothing of the operator's file was ever read, so `serialize`
      # writes the same factory document with or without them, and the merge has no base to
      # protect them with. If the DIRECTORY is writable (the root-owned-file case exactly),
      # `DurableFile`'s rename lands on top of a file gori never opened — and unlike the
      # unparseable path there is no `.corrupt` copy, because that one is written where a parse
      # fails, not where a read does. Deliberately NOT `load_degraded?`, whose third case (a
      # `serialize` that raised AFTER every section applied) leaves memory whole and a reset
      # perfectly safe.
      return ResetResult::Refused if save_blocked_by_load?
      reset_sections
      save(factory_reset: true) ? ResetResult::Saved : ResetResult::Applied
    end

    # Restore the in-memory state, section by section. Mirrors `serialize` below — same
    # helpers, same order, same file for each one.
    private def self.reset_sections : Nil
      reset_appearance
      reset_layout
      reset_statusline
      reset_display
      reset_privacy
      reset_companion
      reset_notifications
      reset_general
      reset_update
      reset_network
      reset_upstream_rules
      reset_outbound_tls
      reset_retention
      reset_listeners
      reset_editor
      reset_tabs
      reset_hostname_overrides
      reset_env
      reset_user_agents
      reset_scan_rules
      reset_oast_providers
      reset_hotkeys
      reset_mine
      reset_fuzzer
      reset_probe
      reset_discover
      reset_decoder
      reset_rewriter
      reset_hooks
      reset_colormarker
      reset_saved_views
      reset_redaction
      reset_mcp
      reset_mcp_permissions
      reset_mcp_features
      # `$KEY` highlighting is cached against this revision, exactly as apply_sections does
      # after a load — the env block just changed underneath every editor showing it.
      Env.bump_highlight_rev
    end

    # Builds the full settings.json document by dispatching to each section's
    # serialize_* helper (defined alongside that section's class_property/parse_*
    # in src/gori/settings/*.cr), in the SAME ORDER the monolithic serialize used to
    # write these keys. JSON object key order is not semantically significant (load
    # reads by key), so this ordering is cosmetic/historical, kept only to make a
    # settings.json diff before/after this split a no-op.
    private def self.serialize : String
      JSON.build(indent: "  ") do |j|
        j.object do
          serialize_appearance(j)
          serialize_layout(j)
          serialize_statusline(j)
          serialize_display(j)
          serialize_privacy(j)
          serialize_companion(j)
          serialize_notifications(j)
          serialize_general(j)
          serialize_update(j)
          serialize_network(j)
          serialize_upstream_rules(j)
          serialize_outbound_tls(j)
          serialize_retention(j)
          serialize_listeners(j)
          serialize_editor(j)
          serialize_tabs(j)
          serialize_hostname_overrides(j)
          serialize_env(j)
          serialize_user_agents(j)
          serialize_scan_rules(j)
          serialize_oast_providers(j)
          serialize_hotkeys(j)
          serialize_mine(j)
          serialize_fuzzer(j)
          serialize_probe(j)
          serialize_discover(j)
          serialize_decoder(j)
          serialize_rewriter(j)
          serialize_hooks(j)
          serialize_colormarker(j)
          serialize_saved_views(j)
          serialize_redaction(j)
          serialize_mcp(j)
          serialize_mcp_permissions(j)
          serialize_mcp_features(j)
        end
      end
    end
  end
end

require "./env"
