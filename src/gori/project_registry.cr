require "file_utils"
require "digest/sha256"
require "./durable_file"
require "./project"
require "./ascii_bytes"
require "./store"
require "./env"
require "./capture_lock"
require "./open_lock"

module Gori
  # Discovers and creates project workspaces under a root directory. Named
  # projects live in `root/<slug>/`; temp projects in `root/.tmp-<token>/`
  # (hidden + ephemeral).
  class ProjectRegistry
    TEMP_PREFIX = ".tmp-"
    # Sidecar holding the verbatim display name, so `list` doesn't reconstruct it
    # (lossily) from the slugified directory. Lives inside the project dir, so it
    # is never itself listed as a project.
    NAME_FILE = ".name"
    # Optional absolute source-workspace binding used by headless integrations
    # such as MCP. A display name alone is not a safe identity: two checkouts can
    # share the same basename, and the globally active TUI project can belong to
    # an entirely different repository.
    WORKSPACE_FILE = ".workspace"
    # Stable, opaque, NAME-INDEPENDENT short id (8 hex chars, like a git short SHA).
    # Written once at create time so a project stays addressable by a unique id
    # prefix even after a rename drifts its display name away from its frozen dir
    # slug. Optional: legacy projects created before this sidecar have none and
    # stay addressable by slug/name (see #find) — no backfill, no write-on-read.
    # Lives inside the project dir, so it is never itself listed as a project.
    ID_FILE = Project::CREATED_MARKER # one spelling: `Project#created` reads this file's time
    # The project `gori run project switch` pinned as the default for a command that names
    # none (#1387): its short id, or its slug for a legacy project. Beside the projects, not in
    # one, and a dot-name so `#list` never mistakes it for a project. Owned here because
    # `#delete` clears it: a project deleted from MCP or the TUI picker otherwise left every
    # later `gori run` refusing a pin that can never resolve again.
    DEFAULT_PIN_FILE = ".cli-default"
    DEFAULT_PIN_LOCK = ".cli-default.lock"
    # The operator's classification labels for a project (`web`, `bugbounty`, `모바일`), one per
    # line. A sidecar beside `.name` rather than a DB setting like the description, because the
    # surfaces that READ tags are listings: the picker's search and the new-project form's
    # suggestions read every project's tags, and a sidecar is one small file where a setting is
    # one database open per project. Case is kept as typed; two spellings differing only in case
    # are one tag (`#normalize_tags`).
    TAGS_FILE     = ".tags"
    TAGS_LOCK     = ".tags.lock"
    MAX_TAGS      = 10
    MAX_TAG_CHARS = 32

    # Why a name gori will not make a directory out of was refused, in the one sentence the
    # three surfaces print verbatim ("gori run project create: …", MCP's INVALID_ARGUMENT,
    # the TUI picker's flash row). Bare "invalid project name" named the verdict and not the
    # rule, so `!!!` and `...` read as gori being broken rather than as a name it cannot
    # slugify. ADVICE, not the predicate: `#slugify` also keeps `_` and any non-ASCII
    # character, so a name gori refuses is one made entirely of `.`, `-`, spaces and other
    # ASCII punctuation — "add a letter or a digit" always fixes it, which is what an
    # operator needs, while spelling the full rule here would only invite a second copy of
    # it. See `#slugify` for why a dot-run must never become a path.
    UNSLUGGABLE_NAME  = "invalid project name: it needs at least one letter or digit"
    INVALID_UTF8_NAME = "invalid project name: it must be valid UTF-8"

    # …and why a RENAME was refused, which is a different rule: a rename never touches the
    # directory slug (see #rename), so the only name it cannot take is an empty one. Its own
    # constant rather than a third wording at the call site: the TUI picker checks this before
    # calling, and a picker disagreeing with the registry about the same refusal is the drift
    # `UNSLUGGABLE_NAME` was extracted to stop.
    BLANK_NAME = "invalid project name: it cannot be blank"

    def initialize(@root : String)
    end

    def default_pin_path : String
      File.join(@root, DEFAULT_PIN_FILE)
    end

    def default_pin : String?
      File.read(default_pin_path).strip.presence
    rescue File::Error
      nil
    end

    # Resolve under the same lock that delete holds through removing the project.
    # Otherwise a switch can publish an id that was deleted after its lookup.
    def pin_default(name : String) : Bool
      return false unless Dir.exists?(@root)
      with_default_pin_lock do
        project = find(name)
        return false unless project
        # Readers see a complete id without taking the writers' lock.
        tmp = File.tempname(".cli-default", ".tmp", dir: @root)
        begin
          File.write(tmp, "#{id_of(project) || slug_of(project)}\n")
          File.rename(tmp, default_pin_path)
        ensure
          File.delete?(tmp)
        end
        true
      end
    end

    def clear_default_pin : Bool
      # An absent pin is already clear. A dangling symlink is still a pin file to unlink.
      return false unless File.info?(default_pin_path, follow_symlinks: false)
      with_default_pin_lock { File.delete?(default_pin_path) }
    rescue ex : IO::Error
      raise Gori::Error.new("could not clear the default project pin at #{default_pin_path}: #{ex.message}")
    end

    # Keep a stable lock inode beside the projects. The pin itself is renamed
    # on switch and removed on clear, so locking it would not serialize writers.
    private def with_default_pin_lock(&)
      with_sidecar_lock(File.join(@root, DEFAULT_PIN_LOCK), "the default project pin") { yield }
    end

    class SidecarBusy < Gori::Error
    end

    # Keep the lock outside the claimed directory: a failed import removes that directory,
    # while another creator may already be waiting on the lock inode. Kernel locks release
    # on process exit, so an abandoned, database-less directory is still available to create.
    private def with_project_claim(dir : String, &)
      locks = File.join(@root, ".claims")
      Paths.ensure_dir(locks)
      slug = File.basename(dir)
      with_sidecar_lock(File.join(locks, slug), "project #{slug.inspect}") { yield }
    end

    private def with_sidecar_lock(path : String, subject : String, &)
      File.open(path, "a", perm: 0o600) do |lock|
        raise SidecarBusy.new("#{subject} is busy — try again") unless OpenLock.acquire_exclusive(lock)
        yield
      end
    end

    # Why a name was refused because it addresses MORE THAN ONE project. A `Gori::Error`, so
    # every surface that already turns one into a sentence (`gori run`, MCP's
    # INVALID_ARGUMENT, `gori mcp --project`'s unbound start) prints it without new plumbing;
    # the message names every candidate by the two handles that are unique (short id, slug).
    class Ambiguous < Gori::Error
      getter candidates : Array(Project)

      def initialize(message : String, @candidates : Array(Project))
        super(message)
      end
    end

    # A valid create/reopen request whose metadata could not be persisted.
    class CreateWriteError < Gori::Error
    end

    # Resolve a project by (case-insensitively, in priority order): its exact short
    # id, its exact directory slug or verbatim display name, or a UNIQUE PREFIX of its
    # short id — git-style abbreviation. Lets `gori mcp --project=api` work when the
    # display name is a non-ASCII phrase stored in `.name`, and `--project=a1b2` work as a
    # short handle decoupled from the (renamable) name.
    #
    # Order matters: the exact matches are tried before the id-prefix, so a hex-like
    # display name can never be shadowed by another project's id prefix. An ambiguous
    # prefix (2+ ids share it) resolves to nothing rather than guessing.
    #
    # Slug and display name are ONE tier, and a name they split between two projects raises
    # `Ambiguous` instead of picking (#1163). Trying the slug first meant `client-2024` —
    # the name `project create` had just reported creating (as slug `client-2024-2`) —
    # resolved to the older `Client 2024` whose slug it happened to be, and every
    # `--project client-2024` wrote into the other engagement's project. Preferring the
    # name instead is the same bug pointed the other way: a script that addressed
    # `Client 2024` by its slug would be silently re-aimed the moment someone created
    # `client-2024`. Refusing is the only answer that is never wrong, and both projects
    # stay reachable by the short id and slug the refusal names.
    #
    # Display names are not unique by design (two checkouts with one basename share one,
    # slugs `api` and `api-2`). When the slug match is ALSO one of the name matches, the
    # slug decides (`--project=api` is `api`, never `api-2` by MRU order); two name matches
    # with no slug among them are ambiguous, the rule `gori run project delete` used to
    # keep for itself — a guess is no better for a write than for an rm_rf.
    def find(name_or_slug : String) : Project?
      q = name_or_slug.strip.downcase
      return nil if q.empty?
      # Both `run --project` and `mcp --project` come through here. An exact ID
      # needs only the winner's display name. Keep the other candidates for
      # the lower tiers without reading every DB and WAL timestamp to sort them.
      projects = [] of Project
      exact = [] of Project
      prefixes = [] of Int32
      each_candidate(with_names: false) do |project|
        if id = id_of(project).try(&.downcase)
          exact << project if id == q
          prefixes << projects.size if id.starts_with?(q)
        end
        projects << project
      end
      return named(first_match(exact)) unless exact.empty?

      projects.map! { |project| named(project) }
      # Git-style abbreviation: a prefix that uniquely identifies ONE project's id.
      find_by_name(projects, name_or_slug.strip, q) || (projects[prefixes.first] if prefixes.size == 1)
    end

    private def find_by_name(projects : Array(Project), query : String, q : String) : Project?
      slugs = projects.select { |project| slug_of(project).downcase == q }
      by_slug = first_match(slugs) unless slugs.empty?
      by_name = projects.select { |project| project.name.downcase == q }
      return by_slug if by_slug && (by_name.empty? || by_name.any? { |p| p.dir == by_slug.dir })
      return by_name.first? if by_slug.nil? && by_name.size <= 1
      by_name.sort_by! { |project| activity_key(project) }
      raise ambiguous(query, by_slug, by_name)
    end

    # Duplicate IDs (copied projects) and case-folded slug collisions
    # resolve to the same row as the first match in #list.
    private def first_match(matches : Array(Project)) : Project
      return matches.first if matches.size == 1
      matches.min_by { |project| activity_key(project) }
    end

    private def ambiguous(query : String, by_slug : Project?, by_name : Array(Project)) : Ambiguous
      candidates = by_slug ? [by_slug] + by_name : by_name
      listed = candidates.map do |p|
        how = by_slug && p.dir == by_slug.dir ? "by slug" : "by name"
        "#{p.name.inspect} #{how} (slug #{slug_of(p)}, id #{id_of(p) || "—"})"
      end
      Ambiguous.new("project '#{query}' is ambiguous — it matches #{listed.join(" and ")}; " \
                    "name one by its slug or short id", candidates)
    end

    # Why `name` cannot be given to a project other than `except`: it is already another
    # project's short id or directory slug, so `#find` would resolve it there first
    # (short id) or refuse it as ambiguous (slug) — a name `create` reports making that
    # then never addresses the project it made (#1163). Nil when the name is free.
    #
    # A name equal to the project's OWN slug is not a collision (renaming `api-2` to
    # `api-2`). `create_or_reopen` asks only before making a NEW project, so a same-name
    # reopen never gets here; a rename onto another project's slug is refused even when that
    # project shares the name, because the slug would still win and the renamed one would
    # answer to nothing.
    def shadowed_name_reason(name : String, except : Project? = nil) : String?
      q = name.strip.downcase
      return nil if q.empty?
      list.each do |p|
        next if except && p.dir == except.dir
        if id_of(p).try(&.downcase) == q
          return "project name #{name.strip.inspect} is already the short id of project #{p.name.inspect} — pick another name"
        end
        if slug_of(p).downcase == q
          return "project name #{name.strip.inspect} is already the directory slug of project " \
                 "#{p.name.inspect} (id #{id_of(p) || "—"}) — pick another name, or use that project"
        end
      end
      nil
    end

    # The on-disk directory name for a project (the slugified workspace dir).
    def slug_of(project : Project) : String
      File.basename(project.dir)
    end

    # The stable short id from the `.id` sidecar, or nil for a legacy project
    # created before ids existed (which stays addressable by slug/name). Parallels
    # workspace_of — a small sidecar read, never an open of the project DB.
    def id_of(project : Project) : String?
      path = File.join(project.dir, ID_FILE)
      # A missing legacy ID is common, especially when listing every project.
      info = File.info?(path)
      return unless info && info.file?
      read_sidecar(path, info.size).strip.presence
    rescue
      nil
    end

    # Resolve a project by the workspace path it was explicitly bound to.
    def find_by_workspace(path : String) : Project?
      wanted = normalized_workspace(path)
      return nil unless Dir.exists?(@root)
      Dir.each_child(@root) do |child|
        next if child.starts_with?(TEMP_PREFIX) || child.starts_with?('.')
        dir = File.join(@root, child)
        next unless (Dir.exists?(dir) rescue false)
        next unless same_workspace?(workspace_in(dir), wanted)
        return Project.new(display_name(dir, child), File.join(dir, Project::DB_FILE))
      end
      nil
    end

    # The canonical workspace bound to this project, if any. Legacy projects do
    # not have this sidecar and remain usable by name/slug.
    def workspace_of(project : Project) : String?
      workspace_in(project.dir)
    end

    # For callers that already have the registry's ordered list.
    def self.default_of(projects : Array(Project)) : Project?
      projects.first?
    end

    # The same head as #list without sorting or reading every display name.
    def most_recent : Project?
      most_recent { true }
    end

    # Several registry paths can name the same database. Preserve the list's
    # tie-break even when selecting by filesystem identity.
    def most_recent(& : String -> Bool) : Project?
      best = nil.as(Project?)
      best_key = nil.as({Time::Span, String}?)
      each_candidate(with_names: false) do |project|
        next unless yield project.db_path
        key = activity_key(project)
        next if (previous = best_key) && previous <= key
        best = project
        best_key = key
      end
      best.try { |project| named(project) }
    end

    # A project together with the sidecar facts a LISTING both filters on and prints: its
    # short id, its directory slug, and the workspace it is bound to. Each of those is a
    # separate small file read, so a surface that filters AND prints them must read them
    # once rather than twice per project — on a host holding a project per worktree that is
    # hundreds of syscalls either way.
    record Entry, project : Project, id : String?, slug : String, workspace : String?,
      tags : Array(String) = [] of String do
      # Whether an operator's free-text narrowing keeps this project. A case-insensitive
      # SUBSTRING over every spelling that ADDRESSES a project, plus the workspace path a
      # headless bind uses. Deliberately looser than `#find`, whose exact/unique-prefix
      # rules answer nothing for the half-remembered name that sends someone to a listing
      # in the first place — and ONE predicate, because `gori run project list --query` and
      # MCP `list_projects{query}` offering the same narrowing must not disagree about what
      # "acme" matches.
      #
      # A needle starting with `#` asks for a TAG and nothing else, by prefix so the picker's
      # live search narrows as the word is typed (`#mo` keeps `mobile`); a bare `#` keeps every
      # tagged project. A plain needle also reaches the tags, by substring like every other
      # spelling here.
      #
      # Against a tag the needle is folded as `normalize_tags` stored it, so `#red team` finds
      # the `red-team` that typing it saved.
      def matches?(needle : String) : Bool
        matches?(Filter.new(needle))
      end

      # A listing or a keystroke folds spaces in the tag query just once.
      struct Filter
        getter needle : String
        getter tag : String
        getter? prefix : Bool

        def initialize(@needle : String)
          prefix = Entry.tag_prefix(@needle)
          @prefix = !prefix.nil?
          @tag = prefix || Entry.tag_query(@needle)
        end

        def matches_field?(value : String?) : Bool
          !!value.try { |v| Entry.contains?(v, needle) }
        end

        def matches_tags?(tags : Array(String)) : Bool
          tags.any? { |v| Entry.contains?(v, tag) }
        end
      end

      def self.tag_prefix(needle : String) : String?
        tag_query(needle.lstrip('#')) if needle.starts_with?('#')
      end

      # A plain ASCII word needs neither trimming nor a regular expression.
      def self.tag_query(value : String) : String
        return value if value.to_slice.all? { |byte| 33 <= byte <= 126 }
        value.strip.gsub(/\s+/, "-")
      end

      def matches?(filter : Filter) : Bool
        return true if filter.needle.empty?
        return true if !filter.prefix? && Entry.contains?(project.name, filter.needle)
        matches_address?(filter)
      end

      # A fuzzy name miss in the picker has already ruled out a substring.
      def matches_address?(filter : Filter) : Bool
        return Entry.matches_tag?(tags, filter.tag) if filter.prefix?
        Entry.contains?(slug, filter.needle) || matches_sidecars?(filter)
      end

      def matches_sidecars?(filter : Filter) : Bool
        filter.matches_field?(id) || filter.matches_field?(workspace) || filter.matches_tags?(tags)
      end

      def self.matches_tag?(tags : Array(String), prefix : String) : Bool
        tags.any? do |tag|
          if tag.ascii_only?
            AsciiBytes.starts_with_ci?(tag.to_slice, prefix.to_slice)
          else
            unicode_prefix?(tag, prefix)
          end
        end
      end

      # A mismatching first letter settles most tag lookups. Stream
      # expanded lowercase characters only as far as the prefix.
      private def self.unicode_prefix?(tag : String, prefix : String) : Bool
        return true if prefix.empty?
        return tag.downcase.starts_with?(prefix) unless tag.valid_encoding? && prefix.valid_encoding?
        chars = Char::Reader.new(prefix)
        tag.each_char do |char|
          char.downcase do |folded|
            return false unless folded == chars.current_char
            return true unless chars.next_char?
          end
        end
        false
      end

      # The needle has already been folded once. Keep Unicode case
      # mapping for non-ASCII metadata, including a hand-edited sidecar.
      def self.contains?(value : String, needle : String) : Bool
        bytes = value.to_slice
        # A literal byte settles most single-letter lookups even for a
        # Unicode workspace or tag. A miss can still match İ or K.
        if needle.bytesize == 1 && 0x61 <= (byte = needle.byte_at(0)) <= 0x7a
          return contains_letter?(value, needle, byte)
        end
        if needle.bytesize > 1 && AsciiBytes.missing_letter?(bytes, needle.byte_at(needle.bytesize - 1))
          return false
        end
        unless AsciiBytes.ascii_only?(bytes)
          return unicode_letter?(value, needle.byte_at(0)) if needle.bytesize == 1 && needle.byte_at(0) < 0x80 && value.valid_encoding?
          return value.downcase.includes?(needle)
        end
        AsciiBytes.contains_ci?(bytes, needle.to_slice)
      end

      private def self.contains_letter?(value : String, needle : String, byte : UInt8) : Bool
        bytes = value.to_slice
        return true if bytes.index(byte) || bytes.index(byte - 0x20_u8)
        source = AsciiBytes.unicode_lowercase_source(byte)
        return false unless source && value.byte_index(source)
        value.valid_encoding? || value.downcase.includes?(needle)
      end

      private def self.unicode_letter?(value : String, byte : UInt8) : Bool
        value.each_char do |char|
          char.downcase { |folded| return true if folded.ord == byte }
        end
        false
      end
    end

    # `list`, with each project's sidecars read once. Same most-recently-active-first order.
    def entries : Array(Entry)
      list.map { |project| entry_for(project) }
    end

    private def entry_for(project : Project, tags : Array(String) = tags_of(project), slug : String = slug_of(project)) : Entry
      Entry.new(project, id_of(project), slug, workspace_of(project), tags)
    end

    # Page, matching count and registry count. Only a search needs the sidecars
    # outside this page. A workspace or tag can match even in a brief listing.
    def entries_page(offset : Int32, limit : Int32, query : String? = nil) : {Array(Entry), Int32, Int32}
      if needle = ProjectRegistry.needle(query)
        filter = Entry::Filter.new(needle)
        return tagged_page(offset, limit, filter.tag) if filter.prefix?
        return matching_page(offset, limit, filter)
      end
      projects = ordered_candidates(with_names: false)
      # CLI --all and short registries need every candidate.
      page = offset == 0 && limit >= projects.size ? projects : projects[offset, limit]? || [] of Project
      rows = page.map { |project| entry_for(named(project), slug: project.name) }
      {rows, projects.size, projects.size}
    end

    # The slug is already present on each candidate. Outside the page it
    # may settle the match without even opening the display name.
    private def matching_page(offset : Int32, limit : Int32, filter : Entry::Filter) : {Array(Entry), Int32, Int32}
      if offset < 0 || limit < 0
        matches = entries
        total = matches.size
        matches.select!(&.matches?(filter))
        return {matches[offset, limit]? || [] of Entry, matches.size, total}
      end
      page = [] of Entry
      matched = 0
      projects = ordered_candidates(with_names: false)
      projects.each do |project|
        slug = project.name
        if matched >= offset && page.size < limit
          entry = entry_for(named(project), slug: slug)
          next unless entry.matches?(filter)
          page << entry
        else
          next unless counts_toward_page?(project, slug, filter)
        end
        matched += 1
      end
      {page, matched, projects.size}
    end

    # A count needs only the first match. A returned row needs all fields.
    private def counts_toward_page?(project : Project, slug : String, filter : Entry::Filter) : Bool
      filter.matches_field?(slug) || filter.matches_field?(display_name(project.dir, slug)) ||
        filter.matches_field?(id_of(project)) || filter.matches_field?(workspace_of(project)) ||
        filter.matches_tags?(tags_of(project))
    end

    # Count every tag hit, but read names, IDs and workspaces only for the page.
    private def tagged_page(offset : Int32, limit : Int32, prefix : String) : {Array(Entry), Int32, Int32}
      projects = ordered_candidates(with_names: false)
      page = [] of Entry
      matched = 0
      projects.each do |project|
        tags = tags_of(project)
        next unless Entry.matches_tag?(tags, prefix)
        page << entry_for(named(project), tags, slug: project.name) if matched >= offset && page.size < limit
        matched += 1
      end
      {page, matched, projects.size}
    end

    # The tags in the `.tags` sidecar, salvaged: `#set_tags` normalized them on the way in, but
    # a hand-edited line `normalize_tags` would refuse must not make every later edit of the
    # project's tags refuse it again. Empty for an untagged or legacy project, and for one
    # whose sidecar cannot be read.
    def tags_of(project : Project) : Array(String)
      read_tags(project)
    rescue IO::Error | Gori::Error
      [] of String
    end

    # An editor needs an actual snapshot: unreadable tags are not an empty list to replace.
    def read_tags(project : Project) : Array(String)
      path = File.join(project.dir, TAGS_FILE)
      info = File.info?(path, follow_symlinks: false)
      return [] of String unless info
      info = File.info(path) if info.symlink?
      raise Gori::Error.new("could not read project tags at #{path}: not a regular file") unless info.file?
      # A hand-edited file may be arbitrarily long. Stop at MAX_TAGS
      # without retaining its tail. Keep small, normal files on one read.
      if info.size > 4096
        File.open(path) do |file|
          file.buffer_size = 4096
          ProjectRegistry.salvage_tags(file.each_line)
        end
      else
        ProjectRegistry.salvage_tags(read_sidecar(path, info.size).each_line)
      end
    end

    # `normalize_tags` for tags gori did not just take from the operator (a sidecar on disk, an
    # archive's manifest): a tag it refuses is dropped rather than raised, and past MAX_TAGS the
    # rest are dropped too.
    def self.salvage_tags(raw : Enumerable(String)) : Array(String)
      kept = collect_tags(raw, salvage: true)
      # A hand-edited "# #name" can expose a second leading hash. Preserve
      # the final normalization after the limit for these unusual lines.
      kept.any?(&.starts_with?('#')) ? normalize_tags(kept) : kept
    end

    # Replace a project's tags (an empty list removes the sidecar), answering what was stored.
    # Raises `Gori::Error` with the reason for a tag `#normalize_tags` refuses, before anything
    # is written.
    def set_tags(project : Project, tags : Enumerable(String), *, expected : Array(String)? = nil) : Array(String)
      replace_tags(project, ProjectRegistry.normalize_tags(tags), expected)
    end

    private def replace_tags(project : Project, tags : Array(String), expected : Array(String)? = nil) : Array(String)
      raise Gori::Error.new("project directory missing") unless Dir.exists?(project.dir)
      return read_tags(project) if tags == expected # An unchanged card adopts the current tags.
      if expected.nil? && tags.empty? && !File.info?(File.join(project.dir, TAGS_FILE), follow_symlinks: false)
        return tags
      end

      # Deletion takes the exclusive database guard. All tag writers take a separate, stable
      # lock because the tag file itself is atomically replaced or unlinked.
      guard = OpenLock.try_shared(project.db_path)
      with_sidecar_lock(File.join(project.dir, TAGS_LOCK), "the project tag file") do
        if expected
          current = read_tags(project)
          return current if current == tags
          unless current == expected
            raise Gori::Error.new("project tags changed elsewhere — cancel and reopen Edit tags to use the saved tags")
          end
        end
        write_tags(project.dir, tags)
      end
      tags
    ensure
      guard.try(&.close)
    end

    private def write_tags(dir : String, tags : Array(String)) : Nil
      path = File.join(dir, TAGS_FILE)
      if tags.empty?
        File.delete?(path)
      else
        DurableFile.write(path, tags.join('\n') + '\n', perm: File::Permissions.new(0o600))
      end
    end

    # Every tag on this host with how many projects carry it, most-used first (ties keep the
    # most-recently-active project's order). Spellings that differ only in case count as one,
    # shown as the spelling most projects use. What the new-project form suggests.
    def self.tag_counts(entries : Array(Entry)) : Array({String, Int32})
      groups = {} of String => Hash(String, Int32)
      entries.each do |e|
        e.tags.each do |t|
          spellings = groups[t.downcase] ||= {} of String => Int32
          spellings[t] = (spellings[t]? || 0) + 1
        end
      end
      # Keep the encounter index for ties without sorting a second copy.
      counted = Array({String, Int32, Int32}).new(groups.size)
      groups.each_value do |spellings|
        winner = spellings.max_by { |(_, n)| n }[0]
        counted << {winner, spellings.sum { |_, n| n }, counted.size}
      end
      counted.sort! { |a, b| a[1] == b[1] ? a[2] <=> b[2] : b[1] <=> a[1] }
      counted.map { |name, count, _| {name, count} }
    end

    # The one rule every surface stores tags under: trimmed, a leading `#` dropped (it is how
    # the picker's search spells a tag, so an operator types it), each whitespace run turned
    # into `-` so a tag stays one word on a row, and a later spelling that differs only in
    # case dropped as a duplicate. Case is otherwise kept, so a non-English tag is stored as
    # typed. Refuses a comma (the separator the CLI and the TUI form split on), control
    # characters, invalid UTF-8, a tag over MAX_TAG_CHARS characters, and more than MAX_TAGS.
    def self.normalize_tags(raw : Enumerable(String)) : Array(String)
      tags = collect_tags(raw, salvage: false)
      raise Gori::Error.new("too many tags: at most #{MAX_TAGS} per project") if tags.size > MAX_TAGS
      tags
    end

    # Retain the first spelling. Compare ASCII tags without building
    # a second array. A strict edit still validates every line.
    private def self.collect_tags(raw : Enumerable(String), *, salvage : Bool) : Array(String)
      tags = [] of String
      folded = nil
      previous = nil
      raw.each do |r|
        # A repeated line has the same spelling and validation outcome.
        # Never retain an arbitrarily long line from a hand-edited file.
        next if previous == r
        previous = r if r.bytesize <= 4 * MAX_TAG_CHARS
        next unless tag = normalize_tag(r, salvage: salvage)
        unless tags.empty?
          if !folded && tags.first.ascii_only? && tag.ascii_only?
            next if tags.any? { |item| same_ascii_tag?(item, tag) }
          else
            # Unicode case folding and downcase differ. Once a non-ASCII
            # spelling occurs, use the original downcase rule throughout.
            seen = folded ||= tags.map(&.downcase)
            key = tag.downcase
            next if seen.includes?(key)
            seen << key
          end
        end
        tags << tag
        break if salvage && tags.size == MAX_TAGS
      end
      tags
    end

    # Both tags are ASCII. Compare their bytes without Unicode case
    # mapping, from the end so labels sharing a prefix diverge early.
    private def self.same_ascii_tag?(left : String, right : String) : Bool
      return false unless left.bytesize == right.bytesize
      i = left.bytesize
      while i > 0
        i -= 1
        return false unless AsciiBytes.downcase(left.byte_at(i)) == AsciiBytes.downcase(right.byte_at(i))
      end
      true
    end

    # A listing silently skips unusable lines. Avoid allocating an
    # exception and its backtrace for each rejection. Edits still raise.
    private def self.normalize_tag(raw : String, *, salvage : Bool) : String?
      return if raw.empty?
      # A stored, printable ASCII tag without spaces or a leading hash
      # already satisfies the length, encoding and character rules.
      if raw.bytesize.in?(1..MAX_TAG_CHARS) && !raw.starts_with?('#') &&
         raw.to_slice.all? { |b| 33 <= b <= 126 && b != ','.ord }
        return raw
      end
      unless raw.valid_encoding?
        return if salvage
        raise Gori::Error.new("invalid tag: it must be valid UTF-8")
      end
      # A stored Unicode tag usually needs no trimming or whitespace
      # normalization. Validate before returning the original spelling.
      return raw if canonical_tag?(raw)
      validate_tag(raw.strip.lstrip('#').strip.gsub(/\s+/, "-"), salvage: salvage)
    end

    private def self.validate_tag(tag : String, *, salvage : Bool) : String?
      return if tag.empty?
      tag.each_char do |char|
        next unless char == ',' || char.control?
        return if salvage
        raise Gori::Error.new("invalid tag #{tag.inspect}: commas and control characters are not allowed")
      end
      if tag.size > MAX_TAG_CHARS
        return if salvage
        raise Gori::Error.new("invalid tag #{tag.inspect}: at most #{MAX_TAG_CHARS} characters")
      end
      tag
    end

    private def self.canonical_tag?(tag : String) : Bool
      return false if tag.empty? || tag.starts_with?('#') || tag.size > MAX_TAG_CHARS
      tag.each_char do |char|
        return false if char.whitespace? || char.control? || char == ','
      end
      true
    end

    # The needle `Entry#matches?` takes: a caller's raw query folded once, or nil when it
    # narrows nothing (absent, blank). Spelled here so the two listings that offer the
    # narrowing cannot fold it differently — a query that is trimmed on one surface and not
    # the other is the same drift as two predicates.
    def self.needle(query : String?) : String?
      return unless value = query.try(&.strip.presence)
      # String#downcase also allocates for a lowercase ASCII query.
      return value if value.to_slice.all? { |byte| byte < 0x80 && !(65 <= byte <= 90) }
      value.downcase
    end

    # A refresh only cares about membership and names. Avoid reading
    # activity timestamps and sorting by them just to discard the order.
    def roster : Set({String, String})
      names = Set({String, String}).new
      each_candidate(with_names: true) { |project| names << {project.dir, project.name} }
      names
    end

    # Existing named projects, most-recently-active first.
    def list : Array(Project)
      ordered_candidates(with_names: true)
    end

    private def ordered_candidates(*, with_names : Bool) : Array(Project)
      projects = [] of Project
      each_candidate(with_names: with_names) { |project| projects << project }
      projects.sort_by! { |project| activity_key(project) }
    end

    # Until a caller needs the display name, keep the directory slug as
    # the fallback name. Activity depends only on the database and its WAL.
    private def each_candidate(with_names : Bool, &) : Nil
      return unless Dir.exists?(@root)
      Dir.each_child(@root) do |child|
        next if child.starts_with?(TEMP_PREFIX) || child.starts_with?('.')
        dir = File.join(@root, child)
        db = File.join(dir, Project::DB_FILE)
        # Looking up a child already requires a traversable directory.
        next unless File.exists?(db)
        yield Project.new(with_names ? display_name(dir, child) : child, db)
      end
    end

    private def named(project : Project) : Project
      Project.new(display_name(project.dir, project.name), project.db_path)
    end

    private def activity_key(project : Project) : {Time::Span, String}
      {Time::UNIX_EPOCH - (project.last_modified || Time::UNIX_EPOCH), project.dir}
    end

    # The verbatim display name from the sidecar, falling back to the directory
    # name for legacy projects created before the name was persisted.
    private def display_name(dir : String, slug : String) : String
      stored_display_name(dir) || slug
    rescue CreateWriteError
      slug
    end

    # A listing can fall back to its slug. Choosing which database a create may update
    # needs to distinguish a missing legacy name from one we cannot read.
    private def stored_display_name(dir : String) : String?
      path = File.join(dir, NAME_FILE)
      info = File.info?(path, follow_symlinks: false)
      return nil unless info
      info = File.info(path) if info.symlink?
      raise CreateWriteError.new("could not read project display name at #{path}: not a regular file") unless info.file?
      read_sidecar(path, info.size).strip.presence
    rescue ex : IO::Error
      raise CreateWriteError.new("could not read project display name at #{path}: #{ex.message}", cause: ex)
    end

    private def write_display_name(dir : String, display : String) : Nil
      DurableFile.write(File.join(dir, NAME_FILE), display, perm: File::Permissions.new(0o600))
    rescue ex : IO::Error | Gori::Error
      raise CreateWriteError.new("could not save project display name in #{dir}: #{ex.message}", cause: ex)
    end

    # Create (or reopen) a named project. A new project's directory starts from
    # its slugified name, and the original name is kept for display.
    # `description` is optional and persisted immediately into the project's
    # settings (so it is available on first open in the Project tab).
    def create(name : String, description : String = "", tags : Array(String)? = nil) : Project
      create_or_reopen(name, description, tags)[0]
    end

    # The display name and directory slug an import under *name* would claim, or the
    # `Gori::Error` #import_database would refuse it with. Creates nothing, so a preview can
    # report a name collision before the operator confirms the import; #import_database still
    # claims the directory atomically, for a peer that wins between the two.
    def import_target(name : String) : {String, String}
      display, base_slug = import_name(name)
      check_import_target(display, base_slug)
      {display, base_slug}
    end

    private def import_name(name : String) : {String, String}
      display = validated_display_name(name)
      base_slug = slugify(display)
      raise Gori::Error.new(UNSLUGGABLE_NAME) if base_slug.empty?
      {display, base_slug}
    end

    private def check_import_target(display : String, base_slug : String) : Nil
      projects = list
      raise Gori::Error.new("project #{display.inspect} already exists — choose another name") \
        if projects.any? { |project| project.name.downcase == display.downcase }
      shadowed_name_reason(display).try { |why| raise Gori::Error.new(why) }
      if project = projects.find { |candidate| slug_of(candidate).downcase == base_slug.downcase }
        raise Gori::Error.new("project slug #{base_slug.inspect} already belongs to " \
                              "#{project.name.inspect} (id #{id_of(project) || "—"}) — choose another name")
      end
      if project = projects.find { |candidate| id_of(candidate).try(&.downcase) == base_slug.downcase }
        raise Gori::Error.new("project name #{display.inspect} would use the short id of " \
                              "#{project.name.inspect} — choose another name")
      end
      # A leftover directory without a database is not a project #list shows, but the import
      # cannot claim it either — say so here rather than only at the directory claim.
      if File.exists?(File.join(@root, base_slug))
        raise Gori::Error.new("project slug #{base_slug.inspect} is already in use — choose another name")
      end
    end

    # Register a validated database snapshot as a NEW project. Unlike #create, importing must
    # never reopen an existing project and replace its database. A directory is claimed
    # atomically, sidecars are written before the DB becomes visible to #list, and the archive's
    # machine-local `.workspace` / lock files are not copied.
    def import_database(name : String, database_path : String, *, tags : Array(String) = [] of String) : Project
      raise Gori::Error.new("project archive database is missing") unless File.file?(database_path)
      display, base_slug = import_name(name)
      Paths.ensure_dir(@root)
      dir = File.join(@root, base_slug)
      with_project_claim(dir) do
        check_import_target(display, base_slug)
        install_database(dir, display, database_path, tags)
      end
    end

    private def install_database(dir : String, display : String, database_path : String,
                                 tags : Array(String)) : Project
      begin
        Dir.mkdir(dir, Paths::DIR_MODE)
        File.chmod(dir, Paths::DIR_MODE) rescue nil
      rescue File::AlreadyExistsError
        # The atomic claim also catches an importer/creator that won after the checks above.
        raise Gori::Error.new("project slug #{File.basename(dir).inspect} is already in use — choose another name")
      end

      begin
        DurableFile.write(File.join(dir, NAME_FILE), display,
          perm: File::Permissions.new(0o600), inherit: false)
        DurableFile.write(File.join(dir, ID_FILE), generate_id,
          perm: File::Permissions.new(0o600), inherit: false)
        project = Project.new(display, File.join(dir, Project::DB_FILE))
        replace_tags(project, ProjectRegistry.salvage_tags(tags)) unless tags.empty?
        staged_db = File.tempname(".gori.db.import", ".tmp", dir: dir)
        File.open(staged_db, "w", perm: File::Permissions.new(0o600)) do |target|
          File.open(database_path, "r") { |source| IO.copy(source, target) }
          target.flush
          target.fsync
        end
        # Publication is the final filesystem operation. Once a reopen can see the DB,
        # no subsequent cleanup can fail and roll it back.
        File.rename(staged_db, project.db_path)
        project
      rescue ex
        FileUtils.rm_rf(dir)
        raise ex
      end
    end

    # #create, plus WHICH of the two it did: `true` = a new project, `false` = reopened one
    # that already existed under that name. Only the registry can answer that honestly — it
    # is the one that resolves the slug — so every caller that reports "created" (CLI, MCP)
    # reads it from here instead of guessing beforehand with #find, which also matches a
    # short-id prefix and would call a brand-new project a reopen.
    #
    # `tags`, when given, replaces the project's tags — on a reopen too, the way a non-empty
    # description does; nil leaves a reopened project's tags alone. Validated before anything
    # touches disk, so a refused tag creates nothing.
    def create_or_reopen(name : String, description : String = "",
                         tags : Array(String)? = nil) : {Project, Bool}
      tags = tags.try { |t| ProjectRegistry.normalize_tags(t) }
      display = validated_display_name(name)
      loop do
        dir = directory_for_create(display)
        if project = reopen_published(dir, display, description, tags)
          return project
        end
        with_project_claim(dir) do
          # A peer may have claimed this slug for a different display name. Release
          # this lock before trying the newly resolved directory.
          next unless directory_for_create(display) == dir
          return create_at(dir, display, description, tags)
        end
      end
    end

    # A published DB cannot be claimed by an import while this guard keeps it open.
    # Reopen without requiring permission to create lock files in the registry root.
    private def reopen_published(dir : String, display : String, description : String, tags : Array(String)?) : {Project, Bool}?
      path = File.join(dir, Project::DB_FILE)
      return unless File.file?(path)
      guard = OpenLock.try_shared(path)
      return unless guard && File.file?(path) && directory_for_create(display) == dir
      create_at(dir, display, description, tags)
    ensure
      guard.try(&.close)
    end

    private def create_at(dir : String, display : String, description : String, tags : Array(String)?) : {Project, Bool}
      db_path = File.join(dir, Project::DB_FILE)
      # A DB at the resolved path is the same thing #list calls an existing project.
      reopened = File.exists?(db_path)
      # Before anything touches disk: a NEW project whose name is already another project's
      # slug or short id would be reported "created" and then never resolve by that name.
      # A reopen is left alone — the project exists, and refusing it strands nothing new.
      unless reopened
        shadowed_name_reason(display).try { |why| raise Gori::Error.new(why) }
      end
      Paths.ensure_dir(dir) # 0700 — the project dir holds a DB of captured secrets
      # Persist the verbatim display name so a later `list` shows "My Project", not
      # the lossy slug "my-project".
      #
      # A reopen keeps the name it already has: the match is case-insensitive, so
      # `create foo` reopening `Foo` used to report "reopened" while quietly renaming it —
      # that is `rename`'s job. Only a reopened legacy project with no name sidecar gets one.
      #
      # Durably, because `File.write` truncates first: a crash or a full disk between the two
      # leaves the picker showing a half-written name, or none. Same helper the
      # settings/CA/marker writes use.
      if reopened && (stored = stored_display_name(dir))
        display = stored
      else
        write_display_name(dir, display)
      end
      write_id_if_absent(dir) # a fresh project gets a stable short id; a reopen keeps its own
      proj = Project.new(display, db_path)
      # Open once even with no description: this creates the DB + runs migrations, and #list
      # SKIPS a directory without one. Leaving it lazy made a freshly created project
      # invisible to `gori run project list` / --project until something captured into it.
      desc = description.strip
      s = Store.open(proj.db_path, retention_flows: Store::RETENTION_UNLIMITED)
      failure = begin
        entries = [] of {String, String?}
        entries << {Project::DESCRIPTION_KEY, desc} unless desc.empty?
        # A BRAND-NEW database is born speaking this install's token grammar, so it says so. The
        # marker's absence means bare (every project written before namespaces existed carries no
        # marker), and a fresh namespaced project that left it absent would hand its first opener a
        # pointless bare → namespaced scan of its own namespaced text — harmless today only because
        # no name in either table is spelled `ENV` or `BIND`. Only when the file did NOT exist
        # before: `create_or_reopen` also REOPENS, and stamping a bare-era database would claim a
        # grammar its bytes are not in and skip the migration that fixes them.
        entries << {Env::PROJECT_SYNTAX_KEY, Settings.env_syntax.to_s.downcase} unless reopened
        raise CreateWriteError.new("could not save project settings — check the database is writable and retry") unless s.set_settings(entries)
        # Replace tags only after the settings commit, while the store still guards this project.
        tags.try { |t| write_create_tags(proj, t, !desc.empty?) }
        nil
      rescue ex
        ex
      end
      # Closing waits for the writer fiber. On Windows this switch must occur after
      # the metadata exception has unwound or the process exits before reporting it.
      s.close
      raise failure if failure
      {proj, !reopened}
    end

    private def write_create_tags(project : Project, tags : Array(String), description_saved : Bool) : Nil
      replace_tags(project, tags)
    rescue ex : IO::Error | Gori::Error
      detail = description_saved ? "project description was saved, but tags were not saved" : "could not save project tags"
      raise CreateWriteError.new("#{detail}: #{ex.message}", cause: ex)
    end

    # Resolve or create the project for a source workspace. Exact path binding
    # wins. An unbound legacy project is never adopted implicitly: selecting its
    # existing traffic requires --project/--db, while automatic selection creates
    # an isolated numeric slug. Directory creation is atomic across MCP processes.
    def create_for_workspace(name : String, workspace_path : String) : Project
      workspace = normalized_workspace(workspace_path)
      if existing = find_by_workspace(workspace)
        return existing
      end

      display = name.strip
      base_slug = slugify(display)
      raise Gori::Error.new(UNSLUGGABLE_NAME) if base_slug.empty?

      # The projects ROOT, not the project dir: the leaf below is claimed with a bare
      # `Dir.mkdir` for its atomicity, and that fails outright (ENOENT) when the root does
      # not exist yet. Every other entry point here goes through `Paths.ensure_dir`, which
      # is mkdir_p, so this was the one that could not run on a fresh `~/.gori` unless the
      # caller had already made the root — `MCP::ProjectResolver` does (`Paths.ensure_dirs`),
      # which is exactly why the gap stayed invisible. Making the registry self-sufficient
      # removes an ordering dependency nothing states.
      Paths.ensure_dir(@root)
      slug = base_slug
      n = 2
      loop do
        dir = File.join(@root, slug)
        if project = claim_workspace_candidate(dir, slug, display, workspace)
          return project
        end
        slug = "#{base_slug}-#{n}"
        n += 1
      end
    end

    private def claim_workspace_candidate(dir : String, slug : String, display : String, workspace : String) : Project?
      with_project_claim(dir) do
        db = File.join(dir, Project::DB_FILE)
        unless Dir.exists?(dir)
          if existing = find_by_workspace(workspace)
            return existing
          end
          claimed = false
          begin
            # Unlike mkdir_p, mkdir is an atomic claim. Two different workspaces
            # racing for the same basename cannot both bind this directory.
            Dir.mkdir(dir, Paths::DIR_MODE)
            claimed = true
            File.chmod(dir, Paths::DIR_MODE) rescue nil
            write_display_name(dir, display)
            write_id_if_absent(dir)
            # Publish the binding last: peers may open the project as soon as they see it.
            DurableFile.write(File.join(dir, WORKSPACE_FILE), workspace,
              perm: File::Permissions.new(0o600))
            return Project.new(display, db)
          rescue File::AlreadyExistsError
            # Another process claimed it after the exists? check; inspect below.
          rescue ex
            # The claim landed but the binding did not (a full disk, a revoked permission).
            # Give the directory back: it holds no data, `list` skips it for having no db,
            # and leaving it would shadow this slug FOREVER — the next attempt sees an
            # existing dir with no binding, walks past it to `-2`, and nothing ever cleans
            # up the one it abandoned. Only ever the directory THIS call created, so the
            # removal cannot touch another project.
            FileUtils.rm_rf(dir) if claimed
            raise ex
          end
        end

        project = Project.new(display_name(dir, slug), db)
        if same_workspace?(workspace_of(project), workspace)
          return project
        end

        nil
      end
    end

    private def directory_for_create(display : String) : String
      slug = slugify(display)
      dir = File.join(@root, unique_slug(slug, display)) unless slug.empty?
      # A workspace claim without a database is not yet visible to find.
      return dir if dir && !File.exists?(File.join(dir, Project::DB_FILE)) && workspace_in(dir)

      # Let find resolve existing projects before a reopen can overwrite tags or a
      # description. A slugified display name can match one of several namesakes.
      if (existing = find(display)) && existing.name.downcase == display.downcase
        return existing.dir
      end

      dir || raise Gori::Error.new(UNSLUGGABLE_NAME)
    end

    # Keep `slug` when the directory is free OR already belongs to a project with the SAME
    # display name (reopen-by-name, the documented behaviour); otherwise append -2/-3/… so two
    # different names that slugify identically ("Test Project" vs "test!project") don't overwrite
    # or merge each other's captured data.
    private def unique_slug(slug : String, display : String) : String
      candidate = slug
      n = 2
      while collides_with_other?(candidate, display)
        candidate = "#{slug}-#{n}"
        n += 1
      end
      candidate
    end

    # True when `slug` is an existing project whose stored display name differs from
    # `display` — i.e. a genuine collision, not a same-name reopen or a leftover empty dir.
    #
    # "Existing" is a real DB **or** a workspace binding. The binding has to count on its own
    # because `create_for_workspace` deliberately claims the directory and leaves the DB for
    # its caller to open — the window is what lets a second MCP process see the binding before
    # SQLite has created anything (spec/mcp/project_resolver_spec.cr states this), and it does
    # not always close a moment later: the MCP entry point degrades to unbound when its
    # `Store.open` fails, and a killed process closes it never. Judging by the DB alone, a
    # differently-named `create` then walked into that directory, overwrote `.name`, and
    # created the db there — silently inheriting the `.workspace` sidecar, so MCP launched in
    # that repository afterwards served the project someone else had made. That is precisely
    # the implicit adoption `create_for_workspace` documents itself as preventing.
    private def collides_with_other?(slug : String, display : String) : Bool
      dir = File.join(@root, slug)
      return false unless Dir.exists?(dir)
      return false unless File.exists?(File.join(dir, Project::DB_FILE)) || workspace_in(dir)
      (stored_display_name(dir) || slug).downcase != display.downcase
    end

    # Reuse the size already checked for small sidecars. A replacement can
    # make that hint stale, so read to EOF and let File.read size the opened
    # file when the hint exceeds 4 KiB, before narrowing it to Int32.
    private def read_sidecar(path : String, size_hint : Int64) : String
      return File.read(path) if size_hint > 4096
      File.open(path) do |file|
        # Read through EOF even if the file changed after the stat.
        # An extra byte lets an exact 4 KiB sidecar stay on this path.
        buffer = uninitialized UInt8[4097]
        file.read_buffering = false
        size = file.read_greedy(buffer.to_slice)
        return String.new(buffer.to_slice[0, size]) if size < buffer.size
        String.build do |io|
          io.write(buffer.to_slice)
          IO.copy(file, io)
        end
      end
    end

    # The sidecar holds the canonical path verbatim, including any trailing whitespace.
    private def workspace_in(dir : String) : String?
      # Unbound projects are common. Avoid raising for each one during a listing.
      path = File.join(dir, WORKSPACE_FILE)
      if info = File.info?(path)
        read_sidecar(path, info.size).presence
      end
    rescue
      nil
    end

    # Assign a stable short id to a freshly created project. WRITE-IF-ABSENT: never
    # overwrites an existing id (it must stay stable across reopens), and it is only
    # ever called from create/create_for_workspace — never from read/list — so
    # legacy projects keep resolving by slug/name until explicitly (re)created.
    # Best-effort: an unwritable id sidecar just leaves the project
    # id-less, still fully addressable by slug/name.
    private def write_id_if_absent(dir : String) : Nil
      path = File.join(dir, ID_FILE)
      return if File.exists?(path)
      File.write(path, generate_id) rescue nil
    end

    # A short, opaque id (8 hex chars → 2^32 space) that no existing project already
    # holds. Collisions are astronomically unlikely for the small project counts
    # gori sees; we still re-roll on the off chance, capped so a corrupt tree can't
    # spin forever (after which a duplicate is harmless — exact-id still resolves,
    # only the prefix of a genuine twin turns ambiguous).
    private def generate_id : String
      taken = list.compact_map { |project| id_of(project).try(&.downcase) }
      10.times do
        candidate = Random::Secure.hex(4)
        return candidate unless taken.includes?(candidate)
      end
      Random::Secure.hex(4)
    end

    # Existing workspace markers retain the path they were written with, including
    # aliases that predate native Windows path resolution.
    private def same_workspace?(bound : String?, wanted : String) : Bool
      return true if bound == wanted
      {% if flag?(:win32) %}
        !bound.nil? && Paths.canonical_file(bound) == Paths.canonical_file(wanted)
      {% else %}
        false
      {% end %}
    end

    private def normalized_workspace(path : String) : String
      expanded = File.expand_path(path)
      begin
        File.realpath(expanded)
      rescue
        expanded
      end
    end

    # A throwaway workspace, deleted when its session closes.
    def temp(token : String) : Project
      dir = File.join(@root, "#{TEMP_PREFIX}#{token}")
      Paths.ensure_dir(dir) # 0700 — even a throwaway workspace holds captured secrets
      Project.new("temp", File.join(dir, Project::DB_FILE), ephemeral: true)
    end

    # Removes a project's directory from disk. Refuses if another LIVE instance holds
    # its capture lock: rm_rf would unlink the db out from under the capturer, which
    # would then keep "successfully" writing flows into a now-pathless inode — a
    # silent, total loss of everything captured after the delete.
    #
    # Returns true when this delete also cleared the pinned `gori run` default.
    #
    # `only_if` is asked while the open lock is held, so a caller that judged the project by its
    # contents (`gori run project prune`) judges the bytes it removes, not ones a writer added
    # since; false refuses the delete.
    def delete(project : Project, only_if : Proc(Bool)? = nil) : Bool
      return false unless Dir.exists?(project.dir)
      # `CaptureLock.try_at` deliberately RE-RAISES a non-contention failure so it is never
      # read as "someone else holds it" (see its comment). That contract is right, and it
      # makes translating the failure this caller's job: on an unwritable or read-only
      # project directory the probe raises `File::AccessDeniedError`, which is not a
      # `Gori::Error` and so sailed past `CLI.run`'s rescue as a raw backtrace on
      # `gori run project delete`. Refuse the delete with a sentence instead — a directory
      # we cannot even open a lock file in is not one to start `rm_rf`-ing.
      held = begin
        CaptureLock.held?(project.dir)
      rescue ex : File::Error
        raise Gori::Error.new("cannot check the capture lock for '#{project.name}': #{ex.message}")
      end
      raise Gori::Error.new("project is in use by another gori instance — stop its capture first") if held
      # Capturing is not the only way to be writing to a project. An MCP server takes no capture
      # lock and still writes issues, notes, repeaters and fuzz history, so the guard above saw
      # nothing while one MCP server deleted the project another was serving — after which the
      # second kept reporting successful writes into an unlinked inode, which is the exact loss
      # the capture guard exists to prevent (reproduced with two servers). `OpenLock` answers the
      # question that was actually being asked: does ANY live process have this database open.
      # HELD across the rm_rf, not probed and released: a peer that opens the database in the gap
      # between the answer and the unlink is exactly the writer this refuses to strand.
      guard = OpenLock.try_exclusive(project.db_path)
      unless guard
        raise Gori::Error.new("project is open in another gori instance — close it there first")
      end
      begin
        raise Gori::Error.new("project changed since it was checked — kept") if only_if && !only_if.call
        delete_with_default_pin(project)
      ensure
        guard.close
      end
    end

    private def delete_with_default_pin(project : Project) : Bool
      with_default_pin_lock do
        # Read after the preflight and before rm_r removes the id the pin names.
        pin = default_pin if File.file?(default_pin_path)
        pinned = pin && (find(pin) rescue nil).try(&.dir) == project.dir
        begin
          FileUtils.rm_r(project.dir)
        rescue ex : File::Error
          raise Gori::Error.new("could not remove #{project.dir}: #{ex.message} (some files may already have been removed)")
        end
        pinned ? clear_deleted_project_pin(project) : false
      end
    rescue ex : IO::Error
      raise Gori::Error.new("could not update the default pin at #{default_pin_path}: #{ex.message}")
    end

    private def clear_deleted_project_pin(project : Project) : Bool
      File.delete?(default_pin_path)
    rescue ex : File::Error
      ::Log.warn { "deleted #{project.dir}, but could not clear the default pin at #{default_pin_path}: #{ex.message}" }
      false
    end

    # Rename a project's display name (the `.name` sidecar). The on-disk directory
    # slug is left alone so an open capture / MCP session keeps its path; only the
    # label shown in the picker and `find` by display name changes. Empty / blank
    # names are rejected the same way create() rejects an unslugifiable name.
    def rename(project : Project, new_name : String) : Project
      display = validated_display_name(new_name)
      raise Gori::Error.new(BLANK_NAME) if display.empty?
      raise Gori::Error.new("project directory missing") unless Dir.exists?(project.dir)
      # The rename twin of `create_or_reopen`'s check: a name that another project's slug or
      # short id already answers to would make `--project NAME` resolve elsewhere or refuse.
      shadowed_name_reason(display, except: project).try { |why| raise Gori::Error.new(why) }
      # A rename replaces the sidecar durably before reporting the new display name.
      DurableFile.write(File.join(project.dir, NAME_FILE), display,
        perm: File::Permissions.new(0o600))
      Project.new(display, project.db_path, project.ephemeral?)
    end

    # Project names reach terminal titles and are persisted verbatim in `.name`; validate the
    # bytes once for every write path so a manifest cannot install ANSI/OSC controls either.
    private def validated_display_name(name : String) : String
      raise Gori::Error.new(INVALID_UTF8_NAME) unless name.valid_encoding?
      display = name.strip
      if display.each_char.any? do |char|
           code = char.ord
           code < 0x20 || (code >= 0x7f && code <= 0x9f)
         end
        raise Gori::Error.new("invalid project name: control characters are not allowed")
      end
      display
    end

    # Slugify a display name into a safe directory name. gsub removes path
    # separators; stripping leading/trailing '-' AND '.' means a dot-only name
    # ("." / ".." / "...") collapses to "" and is rejected by create() — otherwise
    # File.join(@root, slug) would resolve to @root or its parent (traversal).
    private def slugify(name : String) : String
      slug = name.downcase.gsub(/[^a-z0-9._-]+/, "-").strip("-.")
      slug = "_#{slug}" if Paths.device_name?(slug) # `aux` is a device on Windows, not a directory
      return cap_slug(slug) unless slug.empty?
      # An all-non-ASCII display name (e.g. "日本語") has no [a-z0-9] to slugify and would
      # otherwise collapse to "" and be rejected as "invalid project name" — leaving such
      # projects completely unusable via --project. When the name carries real (non-ASCII)
      # content, derive a stable, filesystem-safe fallback slug from its hash so it round-
      # trips (same name → same dir). Only reached when the ASCII slug is empty, so no
      # existing (non-empty-slug) project's directory name ever changes. A purely-ASCII-
      # punctuation name (".", "..", "---", blank) still yields "" and stays rejected — a
      # dot-run must never become a path (traversal).
      return slug unless name.each_char.any? { |c| c.ord > 127 }
      "project-#{Digest::SHA256.hexdigest(name)[0, 10]}"
    end

    # The longest slug a project directory gets. A file name is at most 255 bytes, and a
    # 300-character name failed on every surface with the OS's raw "File name too long"; the
    # headroom below that is for `unique_slug`'s `-2` and the `<slug>.gori` an export defaults
    # to. The slug is ASCII, so characters are bytes.
    MAX_SLUG = 128

    # A slug past MAX_SLUG keeps its head and ends in a hash of the whole slug, so two long
    # names that share the head still get different directories, and the same name (in any
    # letter case, since the slug is lowercase) still reopens its own. Shorter slugs are
    # untouched, and so is a longer one whose directory already exists — a name of 129–255 bytes
    # was a valid directory before the cap, and capping it would open a second, empty project
    # under the same name.
    private def cap_slug(slug : String) : String
      return slug if slug.bytesize <= MAX_SLUG
      return slug if slug.bytesize <= 255 && Dir.exists?(File.join(@root, slug))
      "#{slug[0, MAX_SLUG - 9].rstrip("-.")}-#{Digest::SHA256.hexdigest(slug)[0, 8]}"
    end
  end
end
