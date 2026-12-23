module Gori
  # Single base error for the whole project. Subtype only when a `rescue`
  # actually needs to discriminate (P0 — don't build a hierarchy speculatively).
  class Error < Exception
  end
end
