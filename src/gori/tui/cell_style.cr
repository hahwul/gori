# Termisu's leaf files assume the enclosing class already exists. Declare
# it here so a later require of the full terminal can reopen the same class.
class Termisu
end

require "termisu/color"
require "termisu/attribute"

module Gori::Tui
  alias Color = Termisu::Color
  alias Attribute = Termisu::Attribute
end
