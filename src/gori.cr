# gori — free/open-source TUI web proxy (MITM).
#
# This is the library entrypoint. The executable's behaviour lives in
# `Gori::CLI.run` (added in a later build step); for now this file only
# establishes the module, version, and the single base error type.
module Gori
  VERSION = "0.12.0"

  # Canonical project home — surfaced in the TUI Help → About page (and reusable
  # by the CLI/about screens). Kept beside VERSION as the project's identity.
  REPOSITORY_URL = "https://github.com/hahwul/gori"
end

require "./gori/runtime"
require "./gori/tui"
require "./gori/app"
require "./gori/cli"
