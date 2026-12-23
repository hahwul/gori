require "json"
require "socket"

# A small shop with the flaws a Steps run looks for: `/confirm` answers for a cart nobody paid
# and to a user who does not own it, and `/coupon` takes the same coupon again.
class CheckoutOrigin
  getter port : Int32
  # `METHOD path user`, in arrival order. A request without a session shows `-`.
  getter seen = [] of String
  property login_status = 200
  # Answer every request that had a session with a new one, as a sliding session does.
  property? renews = false

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    @sessions = {} of String => String
    @carts = {} of String => {String, Int32, Bool}
    @ids = 0
    spawn do
      while conn = @server.accept?
        serve_async(conn)
      end
    end
  end

  def session_for(user : String) : String
    mint("s").tap { |sid| @sessions[sid] = user }
  end

  def close : Nil
    @server.close rescue nil
  end

  private def mint(prefix : String) : String
    "#{prefix}#{@ids += 1}"
  end

  private def serve_async(conn : TCPSocket) : Nil
    spawn { serve(conn) }
  end

  private def serve(conn : TCPSocket) : Nil
    conn.read_timeout = 5.seconds
    head = Gori::Proxy::Codec::Http1.read_head(conn) || return
    text = String.new(head)
    method, path = text.split(' ', 3)
    length = text[/^content-length: *(\d+)/im, 1]?.try(&.to_i) || 0
    body = Bytes.new(length)
    conn.read_fully(body)
    user = @sessions[text[/sid=(\w+)/, 1]? || ""]?
    @seen << "#{method} #{path} #{user || "-"}"
    fields = JSON.parse(length > 0 ? String.new(body) : "{}")
    status, headers, answer = answer(path, user, fields)
    headers = "Set-Cookie: sid=#{session_for(user)}\r\n" if user && renews?
    conn << "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\n#{headers}Content-Length: #{answer.bytesize}\r\nConnection: close\r\n\r\n#{answer}"
    conn.flush
  rescue
  ensure
    conn.close rescue nil
  end

  private def answer(path : String, user : String?, fields : JSON::Any) : {Int32, String, String}
    if path == "/login"
      return {@login_status, "", %({"error":"locked"})} if @login_status >= 400
      name = fields["user"].as_s
      return {200, "Set-Cookie: sid=#{session_for(name)}\r\n", {user: name}.to_json}
    end
    return {401, "", %({"error":"login"})} unless user
    if path == "/cart"
      cart = mint("c")
      @carts[cart] = {user, 100, false}
      return {200, "", {cart: cart, total: 100}.to_json}
    end
    cart = fields["cart"]?.try(&.as_s?) || ""
    owner, total, paid = @carts[cart]? || return {404, "", %({"error":"no cart"})}
    case path
    when "/coupon"
      @carts[cart] = {owner, total - 10, paid}
      {200, "", {total: total - 10}.to_json}
    when "/pay"
      @carts[cart] = {owner, total, true}
      {200, "", {paid: total}.to_json}
    else
      {200, "", {order: mint("ord-"), paid: paid, total: total}.to_json}
    end
  end
end

# Fill a project with the checkout: five Repeater sessions, the two extract rules that carry the
# session and the cart from one to the next, and a scenario over them. Returns the scenario id
# and its steps by name.
def checkout_project(store : Gori::Store, bindings : Gori::Bindings, port : Int32) : {Int64, Hash(String, Int64)}
  target = "http://127.0.0.1:#{port}"
  ids = [
    {"login", %({"user":"alice"})}, {"cart", "{}"}, {"coupon", %({"cart":"$BIND.CART"})},
    {"pay", %({"cart":"$BIND.CART"})}, {"confirm", %({"cart":"$BIND.CART"})},
  ].map_with_index do |(name, body), i|
    cookie = name == "login" ? "" : "Cookie: sid=$BIND.SID\r\n"
    request = "POST /#{name} HTTP/1.1\r\nHost: 127.0.0.1\r\n#{cookie}Content-Length: #{body.bytesize}\r\n\r\n#{body}"
    id = store.insert_repeater(target, request.to_slice, false, true, nil, i)
    store.set_repeater_name(id, name)
    id
  end
  bindings.add("SID", "", Gori::ExtractKind::Cookie, "sid").should be_nil
  bindings.add("CART", "path:/cart", Gori::ExtractKind::JsonPath, "cart").should be_nil
  scenario = store.create_steps_scenario("checkout", ids)
  {scenario, {"login", "cart", "coupon", "pay", "confirm"}.to_a.zip(store.steps_items(scenario).map(&.id)).to_h}
end

# The checkout origin, in the syntax whose `$BIND.NAME` its requests carry.
def with_checkout_origin(&)
  origin = CheckoutOrigin.new
  syntax = Gori::Settings.env_syntax
  Gori::Settings.env_syntax = Gori::Env::Syntax::Namespaced
  begin
    yield origin
  ensure
    Gori::Settings.env_syntax = syntax
    origin.close
  end
end

# The same in a project of its own: yields the scenario id and its steps by name.
def with_checkout(&)
  with_checkout_origin do |origin|
    with_store_env do |store|
      bindings = Gori::Bindings.load(store, Gori::SessionSlots.load(store))
      scenario, steps = checkout_project(store, bindings, origin.port)
      Gori::Env.layer = bindings
      yield origin, store, scenario, steps
    end
  end
end
