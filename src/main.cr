# Binary entrypoint. The library (src/gori.cr) has no top-level execution so it
# can be required by specs; this thin file is the shard build target.
require "./gori/linux_link"
require "./gori/gc_markers"

# Crystal resolves methods at compile time but runs library initializers
# in source order. A plain version or help request needs no application tables.
exit if Gori::CLI.print_standalone_info(ARGV)

# Local listings share argument parsing, settings, project checks
# and output handlers. Initialize their dependencies before loading the
# other tools' tables. Keep this in the executable so requiring the library
# never runs a command.
require "option_parser"
require "openssl"
require "levenshtein"
require "log"
require "./gori/error"
require "./gori/win32_signal"
require "./gori/json_nesting"
require "./gori/json_skip"
require "./gori/local_time"
require "./gori/open_files"
require "./gori/flow_source"
require "./gori/proxy/tls/key_log"
require "./gori/settings"
require "./gori/project_registry"
require "./gori/saved_views"
require "./gori/notes"

exit if Gori::CLI.try_local_listing(ARGV)

# The usage report reads settings and a log. It has no server to initialize.
require "./gori/mcp/tool_filter"
require "./gori/cli/mcp_usage"

exit if Gori::CLI.try_local_usage(ARGV)

# Exact help and section listings can use their own parsers here.
exit if Gori::CLI.try_local_reference(ARGV)

# A direct MCP command can run after the shared runtime has loaded.
# Keep the regular dispatcher for config, errors and protocol setup.
# Other argument orders continue through full application startup.
require "./gori/runtime"
require "./gori/cli/mcp"

if ARGV.first? == "mcp"
  Gori::OpenFiles.raise_limit
  Gori::CLI.run
  exit
end

require "./gori"

Gori::OpenFiles.raise_limit
Gori::CLI.run
