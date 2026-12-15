require "base64"
require "../../spec_helper"
require "../../support/probe_harness"

# Adversarial review of `NtlmInfoLeak` at 232d4421e. The FN example FAILS on that commit; the
# guard passes and pins a documented real-world blob.

private LE = IO::ByteFormat::LittleEndian

private def review_ntlm(store, token : String) : Array(String?)
  head = "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: NTLM #{token}\r\nContent-Length: 0\r\n\r\n"
  probe_check(Gori::Probe::Passive::NtlmInfoLeak.new,
    probe_capture_flow(store, head, status: 401, content_type: nil)).map(&.evidence)
end

# A type-2 message with a TargetName and no target-info block: NTLMSSP_NEGOTIATE_TARGET_INFO
# (0x00800000) is clear and the payload starts right after the 40-byte fixed part, as servers
# that predate NTLMv2 target info and Squid's `ntlm_fake_auth` helper send it.
private def target_name_only(domain : String) : Bytes
  units = domain.to_utf16
  io = IO::Memory.new
  io.write("NTLMSSP\0".to_slice)
  io.write_bytes(2_u32, LE)
  io.write_bytes((units.size * 2).to_u16, LE)
  io.write_bytes((units.size * 2).to_u16, LE)
  io.write_bytes(40_u32, LE)
  io.write_bytes(0x00018205_u32, LE) # UNICODE | REQUEST_TARGET | NTLM | ALWAYS_SIGN | TARGET_TYPE_DOMAIN
  io.write(Bytes[1, 2, 3, 4, 5, 6, 7, 8])
  8.times { io.write_byte(0_u8) }
  units.each { |u| io.write_bytes(u, LE) }
  io.to_slice
end

describe "Gori::Probe::Passive::NtlmInfoLeak (review)" do
  it "FN: reports the domain a challenge names in TargetName when it carries no target info" do
    with_store do |store|
      hits = review_ntlm(store, Base64.strict_encode(target_name_only("CORP")))
      hits.size.should eq(1)
      hits[0].not_nil!.should contain("CORP")
    end
  end

  it "guard: decodes the sample challenge of the Davenport NTLM write-up (48-byte header, no Version field)" do
    with_store do |store|
      sample = "TlRMTVNTUAACAAAADAAMADAAAAABAoEAASNFZ4mrze8AAAAAAAAAAGIAYgA8AAAARABPAE0AQQBJAE4AAgAMAEQATwBNAEEASQBOAAEADABT" \
               "AEUAUgBWAEUAUgAEABQAZABvAG0AYQBpAG4ALgBjAG8AbQADACIAcwBlAHIAdgBlAHIALgBkAG8AbQBhAGkAbgAuAGMAbwBtAAAAAAA="
      review_ntlm(store, sample).should eq(["NetBIOS domain DOMAIN; NetBIOS computer SERVER; DNS domain domain.com; DNS computer server.domain.com"])
      review_ntlm(store, sample.rstrip('=')).size.should eq(1)
    end
  end
end
