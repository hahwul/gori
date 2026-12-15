require "./spec_helper"

describe Gori::IpFold do
  it "folds every IPv4 spelling the resolver dials to the dotted quad" do
    {
      "127.0.0.1"                => "127.0.0.1",
      "2130706433"               => "127.0.0.1",
      "0x7f000001"               => "127.0.0.1",
      "0177.1"                   => "127.0.0.1",
      "127.1"                    => "127.0.0.1",
      "::ffff:127.0.0.1"         => "127.0.0.1",
      "::FFFF:7f00:1"            => "127.0.0.1",
      "0:0:0:0:0:ffff:0a00:0005" => "10.0.0.5",
    }.each { |spelling, quad| Gori::IpFold.fold(spelling).should eq(quad) }
  end

  it "reads a four-part quad's leading zeros as the platform resolver does" do
    Gori::IpFold.fold("0177.0.0.1").should eq(Gori::IpFold::OCTAL_QUAD ? "127.0.0.1" : "177.0.0.1")
  end

  it "leaves hostnames and canonical IPv6 addresses alone" do
    %w[example.com 12345.com cafe face.b00c localhost ::1 2001:db8::1 256.1.1.1 1.2.3.4.5 fe80::1%en0 1:2:3].each do |host|
      Gori::IpFold.fold(host).should eq(host)
    end
  end

  it "folds every spelling of an IPv6 address to one text, keeping a zone id" do
    {
      "0:0:0:0:0:0:0:1"      => "::1",
      "0::0001"              => "::1",
      "2001:DB8:0:0:0:0:0:1" => "2001:db8::1",
      "2001:db8::1.2.3.4"    => "2001:db8::102:304",
      "fe80:0:0::1%en0"      => "fe80::1%en0",
    }.each { |spelling, canonical| Gori::IpFold.fold(spelling).should eq(canonical) }
  end
end
