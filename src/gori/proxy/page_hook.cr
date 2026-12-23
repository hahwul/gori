module Gori::Proxy
  # The seam the DOM tab's page script goes through (`Gori::Dom::Hooks`), kept abstract like
  # `FlowSink` and `HeadRewriter` so no transport knows the engine behind it. It is reached
  # through `HeadRewriter#page_hook`, the one object every transport already holds.
  #
  # It is not a Match&Replace rule. A rule is the operator's own edit and History records what it
  # made; this is instrumentation, so it is the LAST step before the client, after the rules, the
  # Intercept hold and the capture. The recorded response stays the one the origin sent, and no
  # surface that reads History (search, Probe, the JavaScript references) meets gori's script.
  abstract class PageHook
    # The bytes one report may carry. `sendBeacon` refuses more than 64 KiB in flight, and the
    # page script falls back to `fetch` past that.
    MAX_REPORT = 256 * 1024

    # One page request the hook took on: what to ask the origin for, and what to do with the
    # answer. Built per request, so it knows which response belongs to a page. A response head
    # alone cannot say: a fetched HTML fragment has the same Content-Type as a page.
    abstract class Page
      # What the flow says about this page, once `takes?` has judged its response. nil for a
      # response that is no page (a redirect, an image), which nobody expects to be hooked.
      getter note : String?

      # `head`, a request head about to be sent or recorded, asking for a body gori can read.
      abstract def request_head(head : Bytes) : Bytes

      # Whether the response under `head` gets the script. Answers for `taken?` and `note`.
      abstract def takes?(head : Bytes) : Bool

      # The last answer, until something after it stopped the page from being hooked.
      getter? taken : Bool = false

      # `head` with the script and its reports allowed and caching off. Leaves the framing alone.
      abstract def response_head(head : Bytes) : Bytes

      # `body` with the script in it.
      abstract def response_body(head : Bytes, body : Bytes) : Bytes

      # The response was taken, and its body could not be buffered after all.
      abstract def give_up(why : String) : Nil
    end

    # Whether any page may be hooked now. Lock-free: asked of every request.
    abstract def active? : Bool

    # The same, for one host. HTTP/2 asks it once per connection (`H2::Relay#gates`).
    abstract def active_for_host?(host : String) : Bool

    # The hook's hold on the request under `head`, the client's own, or nil when it is not a page
    # in scope.
    abstract def page(head : Bytes, scheme : String, host : String, port : Int32) : Page?

    # Whether this request is a report from a hooked page. Asked whether or not hooks are on: a
    # page loaded earlier keeps reporting, and no report may ever reach the origin or History.
    abstract def report?(target : String) : Bool

    # Take one report. Never raises: the body is page-authored.
    abstract def report(target : String, scheme : String, host : String, port : Int32, body : Bytes) : Nil
  end
end
