require "../../spec_helper"
require "../../support/probe_harness"

private def leaks(store, body : String, status = 500) : Array(String?)
  probe_analyze(store, resp_head: "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\n\r\n",
    content_type: "application/json", body: body, status: status).select(&.code.==("error_stack_leak")).map(&.evidence)
end

describe Gori::Probe::Passive::BodyLeaks do
  it "reads a stack trace inside a JSON string" do
    with_store do |store|
      leaks(store, %q({"stack":"TypeError: x is not a function\n    at Object.handler (/srv/app/user.js:12:15)\n    at next (/srv/app/r.js:1:2)"}))
        .should contain("Node.js stack frame")
      leaks(store, %q({"errors":[{"extensions":{"stacktrace":["TypeError: x","    at async Object.user (/srv/app/r.js:4:2)"]}}]}))
        .should contain("Node.js stack frame")
      leaks(store, %q({"trace":"com.acme.UserNotFound: boom\r\n\tat com.acme.UserController.get(UserController.java:42)\r\n"}))
        .should contain("Java stack frame")
      leaks(store, %q({"error":"System.Data.SqlClient.SqlException (0x80131904): Login failed for user"}))
        .should contain(".NET exception")
    end
  end

  it "does not read indented prose in a JSON string as a frame" do
    with_store do |store|
      leaks(store, %q({"text":"we meet at 10:30:15 at the office","b":"    at noon"}), 200).should be_empty
      leaks(store, %q({"code":"import a\n    at the end (see 1:2)"}), 200).should be_empty
    end
  end
end
