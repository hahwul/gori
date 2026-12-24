# Building the shortcut registry also evaluates menu labels and defaults.
# Load the same verb definitions as the application without its entry point.
require "../../src/gori/repeater/transform"
require "../../src/gori/tui/chrome"
require "../../src/gori/tui/keybind"
require "../../src/gori/tui/read_edit"
require "../../src/gori/verbs/*"
