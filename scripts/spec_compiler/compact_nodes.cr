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
