require "../../spec_helper"

describe Gori::Probe::Active::LookAlike do
  # {host, look-alike or nil}.
  [
    {"api.acme.com", "api.acme.com.gori-x-acme.com"},
    {"API.Acme.COM", "api.acme.com.gori-x-acme.com"},
    {"shop.acme.co.uk", "shop.acme.co.uk.gori-x-acme.co.uk"},
    {"acme.test", "acme.test.gori-x-acme.test"},
    {"api.acme.com.", "api.acme.com.gori-x-acme.com"},
    {"10.0.0.5", "10.0.0.5.gori-x-probe.example"},
    {"::1", nil},
    {"[2001:db8::1]", nil},
  ].each do |host, want|
    it "builds #{want.inspect} for #{host.inspect}" do
      Gori::Probe::Active::LookAlike.host(host, "gori-x").should eq(want)
    end
  end
end
