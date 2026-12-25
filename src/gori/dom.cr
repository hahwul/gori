require "./dom/script"
require "./dom/csp"
require "./dom/markup"
require "./dom/stack"
require "./dom/origin_check"
require "./dom/report"
require "./dom/hooks"
require "./dom/redaction"

module Gori
  # What a page does with untrusted input in the browser: the values that reach a DOM sink, and
  # the window's message listeners. gori sees neither on the wire, so a small script added to
  # in-scope pages reports them (`Dom::Hooks`, behind `Proxy::PageHook`). The same script reports
  # the addresses a page shows without asking the server, for the Sitemap (`PageRoutes`).
  #
  #   * `Script`      the page script, its CSP hash and its report path
  #   * `Csp`         the smallest policy edit that lets that script run and report
  #   * `Markup`      where the script goes in a page
  #   * `Report`      one page report, read as untrusted input
  #   * `Hooks`       the switch, the scope gate and the store write
  #
  # The hooks are off whenever a project opens, and only the operator turns them on (P4): they
  # change what the browser is served.
  module Dom
  end
end
