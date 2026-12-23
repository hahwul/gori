require "json"
require "random/secure"
require "../redact"

# REDACTION section (settings.json "redaction"): the named profiles safe evidence export
# applies, which one is active, whether it applies without being asked, and how to find the
# per-install secret behind every placeholder tag (#1035). See settings.cr for the load/save/serialize
# orchestration, and `Gori::Redact` for what a profile means.
#
# Global here, per-project in the project DB (`Store::REDACTION_KEY` — see
# `Redact::Policy`): a profile is engagement CONFIG, and both scopes are real. "never export a
# `password` field" belongs to the operator and follows them everywhere; "this target calls it
# `pwd_hash` and the account number lives at `/data/acct`" belongs to one engagement and must
# not follow them into the next.
module Gori::Settings
  # User-defined profiles, in the order they were written. A profile whose NAME matches a
  # built-in replaces it (see `redaction_profile`) — that is how an operator edits the default
  # list, and the built-in's contents are printed by `gori run redact profiles` so there is
  # something to copy.
  class_property redaction_profiles : Array(Redact::Profile) = [] of Redact::Profile

  # Which profile a safe export uses when the invocation does not name one. Empty = the
  # built-in `default`.
  class_property redaction_active : String = ""

  # Apply the active profile to shareable output WITHOUT a per-invocation flag.
  #
  # Off at the factory, and that is a deliberate choice against the issue's "explicit opt-in
  # path for raw output" read literally: flipping the default under an install that already
  # has scripts reading `gori run show --format raw` would silently change what those scripts
  # get, and a body that comes back with `[REDACTED:…]` where a signature used to be is a
  # debugging session nobody asked for. So the SETTING is the opt-in, once, per install — and
  # from then on `--no-redact` is the explicit path back to raw, exactly as asked.
  class_property? redaction_default : Bool = false

  # The HMAC key behind every placeholder tag lives in `Redact.salt` and nowhere else in memory.
  # On disk it is `Paths.redaction_key_file`, made on first use, or `redaction.salt` here in an
  # install that has one from before that file: that one wins, so its old tags keep their meaning.
  #
  # Not in settings.json, because a plain read of a credential header needs the key
  # (`Redact.mask`), and saving that file from a read cost the operator more than a tag is worth:
  # a file with a typo in it came back as factory defaults, hand formatting was lost, and a
  # `--config` shared by a team received the secret.
  #
  # It is a SECRET, on the terms of `env`'s token values (the tree is 0700 and the file 0600), and
  # `settings export` never carries it (`INSTALL_LOCAL_KEYS`).

  # 32 bytes. The tag is 32 bits of an HMAC-SHA256 and the key only has to be unguessable;
  # this is simply a comfortable margin over the digest's block-fill.
  REDACTION_KEY_BYTES = 32

  # The salt settings.json held at load, "" for none. It keeps that one and is never given another.
  @@redaction_salt_here = ""

  # Arm the redaction engine for this process: make sure there is a key. Every surface about to
  # sanitize calls this first.
  #
  # Returns whether the key is on DISK. `false` means this process made one it could not write
  # (a read-only home), so the placeholders it is about to produce are internally consistent and
  # will NOT correlate with any other session's. That is a fact worth a line on STDERR, not a
  # reason to refuse the export, so it is reported rather than raised. A key already in memory
  # reads as persisted: the only way one gets there is from disk.
  def self.arm_redaction : Bool
    return true unless Redact.salt.empty?
    key = saved_redaction_key
    Redact.salt = key || new_redaction_key
    !key.nil?
  end

  # The key for `Redact.mask`, which a plain read reaches. Nobody asked for redaction there, so
  # there is no notice to carry "these tags match no other session": a key that could not be saved
  # is dropped, and the masks print without a tag.
  def self.arm_header_tags : Nil
    return unless Redact.salt.empty?
    Redact.salt = "" unless arm_redaction
  end

  private def self.new_redaction_key : String
    Random::Secure.hex(REDACTION_KEY_BYTES)
  end

  # The key file's content, made under a lock when there is none, so two processes that start
  # together share one. nil when it can be neither read nor written; a file that is there and
  # cannot be read is left alone.
  private def self.saved_redaction_key : String?
    path = Paths.redaction_key_file
    read_redaction_key(path) || begin
      Paths.ensure_dir(File.dirname(path), tighten: false)
      File.open("#{path}.lock", "a", 0o600) do |lock|
        next nil unless OpenLock.acquire_exclusive(lock)
        read_redaction_key(path) || new_redaction_key.tap do |key|
          DurableFile.write(path, key, perm: File::Permissions.new(0o600))
        end
      end
    end
  rescue IO::Error | Gori::Error
    nil
  end

  private def self.read_redaction_key(path : String) : String?
    File.read(path).strip.presence
  rescue File::NotFoundError
    nil
  end

  # Tolerant parse, like every other list section: a non-object node keeps the current values,
  # an entry with no usable name is dropped, and a field of the wrong JSON type is skipped
  # rather than raising — a hand-edited file must not be able to take the whole load down (see
  # `@@load_partial`).
  private def self.parse_redaction(node : JSON::Any?) : Nil
    h = node.try(&.as_h?) || return
    h["active"]?.try(&.as_s?).try { |v| self.redaction_active = v.strip }
    self.redaction_default = load_bool(h, "default", redaction_default?)
    if salt = h["salt"]?.try(&.as_s?).try(&.strip).presence
      Redact.salt = @@redaction_salt_here = salt
    end
    h["profiles"]?.try(&.as_a?).try { self.redaction_profiles = Redact::Profile.list_from_json(h["profiles"]) }
  end

  # Factory reset for this section (dispatched by Settings.reset_to_factory).
  #
  # The SALT is deliberately kept, which is why it is not named here. Resetting settings is "put
  # the tool back the way it shipped"; discarding the salt would additionally break every
  # placeholder in every artifact already written, silently and with no way back, which is not
  # something a reset should be able to do.
  private def self.reset_redaction : Nil
    self.redaction_profiles = [] of Redact::Profile
    self.redaction_active = ""
    self.redaction_default = false
  end

  # Omitted entirely at the factory default, like the other optional sections, so an untouched
  # install keeps a settings.json free of values nobody chose. A salt it already holds is enough
  # to write the section: losing it would cost the operator the correlation between yesterday's
  # export and today's.
  private def self.serialize_redaction(j : JSON::Builder) : Nil
    salt = Redact.salt == @@redaction_salt_here ? Redact.salt : ""
    return if redaction_profiles.empty? && redaction_active.empty? && !redaction_default? && salt.empty?
    j.field "redaction" do
      j.object do
        j.field "active", redaction_active unless redaction_active.empty?
        j.field "default", true if redaction_default?
        j.field "salt", salt unless salt.empty?
        unless redaction_profiles.empty?
          j.field "profiles" do
            j.array { redaction_profiles.each(&.build_json(j)) }
          end
        end
      end
    end
  end
end
