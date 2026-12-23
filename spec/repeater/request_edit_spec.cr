require "../spec_helper"

# The merge itself is driven through `gori run repeater`'s wrapper in
# spec/cli/run/repeater_headers_spec.cr; what is pinned here is what only the shared form has.
describe Gori::Repeater::RequestEdit do
  head = "POST /t HTTP/1.1\nHost: h\nX-A: 1\n\n".to_slice

  it "takes a body as final bytes, never expanded, and keeps each line's own terminator" do
    body = Bytes[0x24, 0x00, 0xff]
    wire, pinned = Gori::Repeater::RequestEdit.apply(head, "x".to_slice, [{"x-a", " 2"}], body, nil)
    wire.should eq("POST /t HTTP/1.1\nHost: h\nx-a: 2\nContent-Length: 3\n\n".to_slice + body)
    pinned.should be_false
  end

  it "hands back the stored bytes when nothing is edited" do
    wire, pinned = Gori::Repeater::RequestEdit.apply(head, "x".to_slice, [] of {String, String}, nil, nil)
    wire.should eq(head + "x".to_slice)
    pinned.should be_false
  end
end
