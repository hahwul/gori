require "../../spec_helper"

# Round 3 review of `Probe::Active::LookAlike`, now shared by three rules (WebSocket origin,
# CORS, OAuth redirect_uri). FAILS against the branch under review.
describe "review r3: LookAlike" do
  # A browser keeps the dot of `https://api.acme.com./` in `Host` and in its origin, so a flow
  # captured that way has it in `row.host` (and a redirect_uri can be written with one). The
  # base domain is then read as `com.` and the name gets an empty label, which no allowlist
  # check and no URL parser treats as a host: the leg is sent and can only be refused.
  it "FN: a host with a trailing dot still gets a well-formed look-alike under its base domain" do
    name = Gori::Probe::Active::LookAlike.host("api.acme.com.", "gori-cors").not_nil!
    name.should_not contain("..")
    name.rchop('.').should end_with("gori-cors-acme.com")
  end
end
