require "base64"
require "../../spec_helper"
require "../../support/probe_harness"

private LE = IO::ByteFormat::LittleEndian

private def av_pairs(pairs : Array({Int32, String}), *, eol = true) : Bytes
  io = IO::Memory.new
  pairs.each do |(id, value)|
    units = value.to_utf16
    io.write_bytes(id.to_u16, LE)
    io.write_bytes((units.size * 2).to_u16, LE)
    units.each { |u| io.write_bytes(u, LE) }
  end
  if eol
    io.write_bytes(0_u16, LE)
    io.write_bytes(0_u16, LE)
  end
  io.to_slice
end

# An NTLMSSP message (MS-NLMP §2.2.1.2) with `info` as its target-info buffer at offset 56 and
# an optional TargetName after it.
private def ntlm_message(info : Bytes, *, type = 2, info_len : Int32? = nil, info_offset : Int32? = nil,
                         name = Bytes.empty, name_len : Int32? = nil, flags = 0xe2898215_u32) : Bytes
  io = IO::Memory.new
  io.write("NTLMSSP\0".to_slice)
  io.write_bytes(type.to_u32, LE)
  io.write_bytes((name_len || name.size).to_u16, LE) # TargetNameFields
  io.write_bytes(name.size.to_u16, LE)
  io.write_bytes((56 + info.size).to_u32, LE)
  io.write_bytes(flags, LE)               # NegotiateFlags
  io.write(Bytes[1, 2, 3, 4, 5, 6, 7, 8]) # ServerChallenge
  8.times { io.write_byte(0_u8) }         # Reserved
  len = info_len || info.size
  io.write_bytes(len.to_u16, LE)
  io.write_bytes(len.to_u16, LE)
  io.write_bytes((info_offset || 56).to_u32, LE)
  io.write(Bytes[10, 0, 0x63, 0x45, 0, 0, 0, 15]) # Version
  io.write(info)
  io.write(name)
  io.to_slice
end

private def utf16(s : String) : Bytes
  io = IO::Memory.new
  s.to_utf16.each { |u| io.write_bytes(u, LE) }
  io.to_slice
end

# A type-2 message with a TargetName and no target-info block: NTLMSSP_NEGOTIATE_TARGET_INFO
# (0x00800000) is clear and the payload starts right after the 40-byte fixed part, as servers
# that predate NTLMv2 target info and Squid's `ntlm_fake_auth` helper send it.
private def target_name_only(name : Bytes, *, flags = 0x00018205_u32, name_len : Int32? = nil) : Bytes
  io = IO::Memory.new
  io.write("NTLMSSP\0".to_slice)
  io.write_bytes(2_u32, LE)
  io.write_bytes((name_len || name.size).to_u16, LE)
  io.write_bytes(name.size.to_u16, LE)
  io.write_bytes(40_u32, LE)
  io.write_bytes(flags, LE) # UNICODE | REQUEST_TARGET | NTLM | ALWAYS_SIGN | TARGET_TYPE_DOMAIN
  io.write(Bytes[1, 2, 3, 4, 5, 6, 7, 8])
  8.times { io.write_byte(0_u8) }
  io.write(name)
  io.to_slice
end

# The sample challenge of the Davenport NTLM write-up: a 48-byte header with no Version field.
private DAVENPORT = "TlRMTVNTUAACAAAADAAMADAAAAABAoEAASNFZ4mrze8AAAAAAAAAAGIAYgA8AAAARABPAE0AQQBJAE4AAgAMAEQATwBNAEEASQBOAAEADABT" \
                    "AEUAUgBWAEUAUgAEABQAZABvAG0AYQBpAG4ALgBjAG8AbQADACIAcwBlAHIAdgBlAHIALgBkAG8AbQBhAGkAbgAuAGMAbwBtAAAAAAA="

private CORP = [{2, "CORP"}, {1, "WEB01"}, {4, "corp.example.local"}, {3, "web01.corp.example.local"},
                {5, "corp.example.local"}, {7, "\u0001\u0002\u0003\u0004"}]
private CORP_EVIDENCE = "NetBIOS domain CORP; NetBIOS computer WEB01; DNS domain corp.example.local; " \
                        "DNS computer web01.corp.example.local; DNS tree corp.example.local"

private def b64(bytes : Bytes) : String
  Base64.strict_encode(bytes)
end

# A SPNEGO negTokenResp wrapping the NTLM message, as `Negotiate` sends it. The rule reads the
# NTLMSSP signature wherever it sits, so the ASN.1 bytes only have to precede it.
private def spnego(msg : Bytes) : Bytes
  wrapper = Bytes[0xa1, 0x81, 0xf0, 0x30, 0x81, 0xed, 0xa0, 0x03, 0x0a, 0x01, 0x01, 0xa1, 0x0c, 0x06, 0x0a,
    0x2b, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x02, 0x02, 0x0a, 0xa2, 0x81, 0xd7, 0x04, 0x81, 0xd4]
  io = IO::Memory.new
  io.write(wrapper)
  io.write(msg)
  io.to_slice
end

private TYPE2     = ntlm_message(av_pairs(CORP))
private TRUNC     = ntlm_message(av_pairs(CORP))[0, 80]
private PAIR_LIES = begin
  info = av_pairs([{2, "CORP"}])
  info[2] = 0xff_u8 # the first pair claims 255 bytes
  ntlm_message(info)
end

# {row, status, header lines, expected evidence or nil for a refusal}
private ROWS = [
  {"type-2 challenge under WWW-Authenticate: NTLM", 401, "WWW-Authenticate: NTLM #{b64(TYPE2)}\r\n", CORP_EVIDENCE},
  {"Negotiate wrapping NTLM in SPNEGO", 401, "WWW-Authenticate: Negotiate #{b64(spnego(TYPE2))}\r\n", CORP_EVIDENCE},
  {"TargetName only, UTF-16LE", 401, "WWW-Authenticate: NTLM #{b64(target_name_only(utf16("CORP")))}\r\n", "Target domain CORP"},
  {"TargetName only, OEM", 401, "WWW-Authenticate: NTLM #{b64(target_name_only("CORP".to_slice, flags: 0x00018204_u32))}\r\n", "Target domain CORP"},
  {"TargetName only, a server target", 401, "WWW-Authenticate: NTLM #{b64(target_name_only(utf16("WEB01"), flags: 0x00028205_u32))}\r\n", "Target server WEB01"},
  {"TargetName when the AV pairs name nothing", 401,
   "WWW-Authenticate: NTLM #{b64(ntlm_message(av_pairs([{6, "\u0002\u0000"}]), name: utf16("CORP")))}\r\n", "Target domain CORP"},
  {"target info first, TargetName ignored", 401,
   "WWW-Authenticate: NTLM #{b64(ntlm_message(av_pairs([{2, "CORP"}]), name: utf16("OTHER")))}\r\n", "NetBIOS domain CORP"},
  {"the Davenport sample", 401, "WWW-Authenticate: NTLM #{DAVENPORT}\r\n",
   "NetBIOS domain DOMAIN; NetBIOS computer SERVER; DNS domain domain.com; DNS computer server.domain.com"},
  {"the Davenport sample without padding", 401, "WWW-Authenticate: NTLM #{DAVENPORT.rstrip('=')}\r\n",
   "NetBIOS domain DOMAIN; NetBIOS computer SERVER; DNS domain domain.com; DNS computer server.domain.com"},
  {"Proxy-Authenticate on a 407, an intermediary's challenge", 407, "Proxy-Authenticate: NTLM #{b64(TYPE2)}\r\n", nil},
  {"TargetName length past the blob", 401, "WWW-Authenticate: NTLM #{b64(target_name_only(utf16("CORP"), name_len: 400))}\r\n", nil},
  {"TargetName that lies beside a target info that names nothing", 401,
   "WWW-Authenticate: NTLM #{b64(ntlm_message(av_pairs([{6, "\u0002\u0000"}]), name: utf16("CORP"), name_len: 400))}\r\n", nil},
  {"no target info and an empty TargetName", 401, "WWW-Authenticate: NTLM #{b64(target_name_only(Bytes.empty))}\r\n", nil},
  {"NTLM after a Basic header line", 401, "WWW-Authenticate: Basic realm=\"x\"\r\nWWW-Authenticate: NTLM #{b64(TYPE2)}\r\n", CORP_EVIDENCE},
  {"NTLM last in one comma list", 401, "WWW-Authenticate: Basic realm=\"a, b\", Negotiate, NTLM #{b64(TYPE2)}\r\n", CORP_EVIDENCE},
  {"lower-case scheme", 401, "WWW-Authenticate: ntlm #{b64(TYPE2)}\r\n", CORP_EVIDENCE},
  {"non-ASCII UTF-16LE names", 401,
   "WWW-Authenticate: NTLM #{b64(ntlm_message(av_pairs([{2, "ÉQUIPE"}, {3, "서버01.corp.local"}])))}\r\n",
   "NetBIOS domain ÉQUIPE; DNS computer 서버01.corp.local"},
  {"a name written twice", 401,
   "WWW-Authenticate: NTLM #{b64(ntlm_message(av_pairs([{2, "CORP"}, {2, "CORP"}])))}\r\n", "NetBIOS domain CORP"},
  {"bare NTLM offer", 401, "WWW-Authenticate: NTLM\r\nWWW-Authenticate: Negotiate\r\n", nil},
  {"type-1 message", 401, "WWW-Authenticate: NTLM #{b64(ntlm_message(av_pairs(CORP), type: 1))}\r\n", nil},
  {"type-3 message", 401, "WWW-Authenticate: NTLM #{b64(ntlm_message(av_pairs(CORP), type: 3))}\r\n", nil},
  {"Kerberos token under Negotiate", 401, "WWW-Authenticate: Negotiate oYG3MIG0oAMKAQChCwYJKoZIgvcSAQICooGfBIGcYIGZBgkqhkiG9xIBAgICAG+BiTCBhqADAgEFoQMCAQ+iejB4oAMCARKicQRv\r\n", nil},
  {"blob cut inside the target info", 401, "WWW-Authenticate: NTLM #{b64(TRUNC)}\r\n", nil},
  {"target-info length past the blob", 401, "WWW-Authenticate: NTLM #{b64(ntlm_message(av_pairs(CORP), info_len: 4000))}\r\n", nil},
  {"target-info offset past the blob", 401, "WWW-Authenticate: NTLM #{b64(ntlm_message(av_pairs(CORP), info_offset: 0x7fff_ffff))}\r\n", nil},
  {"AV pair length past the buffer", 401, "WWW-Authenticate: NTLM #{b64(PAIR_LIES)}\r\n", nil},
  {"AV list with no terminator", 401, "WWW-Authenticate: NTLM #{b64(ntlm_message(av_pairs(CORP, eol: false)))}\r\n", nil},
  {"more AV pairs than any real challenge carries", 401,
   "WWW-Authenticate: NTLM #{b64(ntlm_message(av_pairs([{2, "CORP"}] * 40)))}\r\n", nil},
  {"empty target info", 401, "WWW-Authenticate: NTLM #{b64(ntlm_message(Bytes.empty))}\r\n", nil},
  {"only the terminator", 401, "WWW-Authenticate: NTLM #{b64(ntlm_message(av_pairs([] of {Int32, String})))}\r\n", nil},
  {"only flag and timestamp pairs", 401,
   "WWW-Authenticate: NTLM #{b64(ntlm_message(av_pairs([{6, "\u0002\u0000"}, {7, "abcd"}])))}\r\n", nil},
  {"invalid Base64", 401, "WWW-Authenticate: NTLM !!!!not-base64!!!!\r\n", nil},
  {"Basic challenge", 401, "WWW-Authenticate: Basic realm=\"corp\"\r\n", nil},
  {"challenge under an unrelated header", 200, "X-Auth: NTLM #{b64(TYPE2)}\r\n", nil},
]

describe Gori::Probe::Passive::NtlmInfoLeak do
  ROWS.each do |(row, status, headers, expected)|
    it(expected ? "fires: #{row}" : "refuses: #{row}") do
      with_store do |store|
        head = "HTTP/1.1 #{status} Unauthorized\r\n#{headers}Content-Length: 0\r\n\r\n"
        dets = probe_check(Gori::Probe::Passive::NtlmInfoLeak.new,
          probe_capture_flow(store, head, status: status, content_type: nil))
        if expected
          dets.size.should eq(1)
          dets[0].evidence.should eq(expected)
          dets[0].severity.should eq(Gori::Store::Severity::Low)
          dets[0].category.should eq(Gori::Probe::Category::INFOLEAK)
        else
          dets.should be_empty
        end
      end
    end
  end

  it "never raises on hostile blobs, and keeps evidence clean text" do
    with_store do |store|
      lone_surrogate = ntlm_message(Bytes[2, 0, 4, 0, 0x00, 0xd8, 0x41, 0, 0, 0, 0, 0])
      odd_length = ntlm_message(Bytes[2, 0, 3, 0, 0x41, 0, 0x42, 0, 0, 0, 0, 0])
      controls = ntlm_message(av_pairs([{2, "CO\u0007RP\u202E\u0000"}]))
      cases = {
        b64(lone_surrogate)                   => "NetBIOS domain \uFFFDA",
        b64(controls)                         => "NetBIOS domain CORP",
        b64(odd_length)                       => nil,
        "A" * 200_000                         => nil,
        b64(Bytes[0x4e, 0x54, 0x4c, 0x4d])    => nil,
        b64("NTLMSSP\0".to_slice)             => nil,
        b64(Random.new(7).random_bytes(4096)) => nil,
        b64(TYPE2) + "%%%"                    => nil,
      }
      cases.each do |token, expected|
        detail = probe_capture_flow(store, "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: NTLM #{token}\r\n\r\n",
          status: 401, content_type: nil)
        probe_check(Gori::Probe::Passive::NtlmInfoLeak.new, detail).map(&.evidence).should eq(expected ? [expected] : [] of String?)
      end
    end
  end

  it "caps the evidence of a long name" do
    with_store do |store|
      long = ntlm_message(av_pairs([{4, "d" * 300}]))
      head = "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: NTLM #{b64(long)}\r\n\r\n"
      det = probe_analyze(store, resp_head: head, status: 401, content_type: nil).find { |d| d.code == "ntlm_info_leak" }
      det.not_nil!.evidence.should eq("DNS domain #{"d" * 64}")
    end
  end

  it "looks at the first few challenges of an answer and no more" do
    with_store do |store|
      offer = ->(before : Int32) {
        probe_check(Gori::Probe::Passive::NtlmInfoLeak.new, probe_capture_flow(store,
          "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: #{"NTLM A," * before} NTLM #{b64(TYPE2)}\r\n\r\n", status: 401, content_type: nil)).size
      }
      offer.call(3).should eq(1)
      Time.measure { offer.call(20_000).should eq(0) }.should be < 250.milliseconds
    end
  end
end
