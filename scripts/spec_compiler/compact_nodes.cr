# Crystal inlines two node pointers and a tail array in every list. Most
# lists are empty or have one entry. Keep those in one word, promoting
# to Crystal's own SmallNodeList for the remaining cases.
#
# An observer list can also have an enclosing call. Reserve a bare Call
# for that role and store a Call used as an ordinary observer in a group.
# A dependency list has no reserved node type.
alias Crystal::NodeLinks = Crystal::CompactNodes(Nil)
alias Crystal::Observers = Crystal::CompactNodes(Crystal::Call)

struct Crystal::CompactNodes(Reserved)
  include Enumerable(ASTNode)

  private class Group
    property enclosing_call : Call?
    getter nodes : SmallNodeList

    def initialize(@nodes, @enclosing_call)
    end

    def push(node)
      @nodes.push(node)
    end

    def reject!(& : ASTNode ->)
      @nodes.reject! { |node| yield node }
    end
  end

  @entry : (ASTNode | Group)?

  private def nodes : SmallNodeList
    case entry = @entry
    when Group         then entry.nodes
    when Nil, Reserved then SmallNodeList.new
    else                    SmallNodeList.new.push(entry)
    end
  end

  def enclosing_call
    case entry = @entry
    when Group    then entry.enclosing_call
    when Reserved then entry
    end
  end

  def enclosing_call=(call : Call?)
    case entry = @entry
    when Group         then entry.enclosing_call = call
    when Nil, Reserved then @entry = call
    else                    @entry = Group.new(nodes, call) if call
    end
  end

  def each(& : ASTNode ->)
    nodes.each { |node| yield node }
  end

  def size
    nodes.size
  end

  def push(node : ASTNode) : self
    if (entry = @entry).is_a?(Group)
      entry.push(node)
    elsif entry || node.is_a?(Reserved)
      @entry = Group.new(nodes.push(node), enclosing_call)
    else
      @entry = node
    end
    self
  end

  def concat(nodes : Enumerable(ASTNode)) : self
    nodes.each { |node| push(node) }
    self
  end

  def reject!(& : ASTNode ->) : self
    case entry = @entry
    when Group then entry.reject! { |node| yield node }
    when Nil, Reserved
    else @entry = nil if yield entry
    end
    self
  end
end

# Allocate the fields for blocks, named arguments, macro expansions and
# uncommon lookup state only when a call needs them. The compiler also
# clears fields during inference, so assigning nil must update an existing
# record without allocating a new one.
class Crystal::Call
  private class Extras
    property block : Block?
    property block_arg : ASTNode?
    property named_args : Array(NamedArgument)?
    property before_vars : MetaVars?
    property with_scope : Type?
    property expanded : ASTNode?
    property expanded_macro : Macro?
    property subclass_notifier : Type?
    property visibility = Visibility::Public
    property? uses_with_scope = false
  end

  @extras : Extras?

  {% for name in %w[block block_arg named_args before_vars with_scope expanded expanded_macro subclass_notifier] %}
    def {{ name.id }}
      @extras.try(&.{{ name.id }})
    end

    def {{ name.id }}=(value)
      (@extras ||= Extras.new).{{ name.id }} = value if value || @extras
      value
    end
  {% end %}

  def visibility
    @extras.try(&.visibility) || Visibility::Public
  end

  def visibility=(visibility : Visibility)
    (@extras ||= Extras.new).visibility = visibility if @extras || !visibility.public?
    visibility
  end

  def uses_with_scope?
    @extras.try(&.uses_with_scope?) || false
  end

  def uses_with_scope=(value : Bool)
    (@extras ||= Extras.new).uses_with_scope = value if value || @extras
    value
  end
end

# Most typed methods have no override chain or target-specific attributes.
class Crystal::Def
  private class Extras
    property previous : DefWithMetadata?
    property next : Def?
    property target_features : String?
    property target_cpu : String?
    property yield_vars : Array(Var)?
    property self_restriction_type : Type?
  end

  @extras : Extras?

  {% for name in %w[previous next target_features target_cpu yield_vars self_restriction_type] %}
    def {{ name.id }}
      @extras.try(&.{{ name.id }})
    end

    def {{ name.id }}=(value)
      (@extras ||= Extras.new).{{ name.id }} = value if value || @extras
      value
    end
  {% end %}
end
