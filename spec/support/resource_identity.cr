# A failed identity or nil check can make Crystal generate printers for
# every object reachable from a runner, database or connection. Show the
# concrete type and identity of these live resources in integration specs.
# Arrays, records and other values keep their usual field-level diagnostics.
module SpecResourceIdentity
  def pretty_print(pp) : Nil
    pp.text "#<#{self.class}:0x#{object_id.to_s(16)}>"
  end
end

abstract class IO
  include SpecResourceIdentity
end

class Gori::Store
  include SpecResourceIdentity
end

abstract class Gori::Verb::ExecContext
  include SpecResourceIdentity
end

# An Overlay-typed field otherwise needs a printer for every modal.
abstract class Gori::Tui::Overlay
  include SpecResourceIdentity
end

abstract class Gori::Fuzz::Backend
  include SpecResourceIdentity
end

abstract class Gori::Repeater::Pool
  include SpecResourceIdentity
end

class Gori::Fuzz::Engine
  include SpecResourceIdentity
end

class Gori::Miner::Engine
  include SpecResourceIdentity
end

class Gori::Discover::Engine
  include SpecResourceIdentity
end

class Gori::Sequencer::Engine
  include SpecResourceIdentity
end
