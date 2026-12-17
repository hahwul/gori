require "../../src/gori"
require "base64"

# Real documents of each native-serialization format, shared by `binary_document_readers_spec`
# and the four reader specs under `spec/decoder/serialized/`. Each was produced by a
# reference implementation and checked back through one (`javaobj-py3` for the Java stream,
# `pickletools` for the pickle) rather than typed out — a hand-written stream only proves the
# spec agrees with what its author believed the format says, which is the failure a reader's
# spec exists to catch.
module SerializedVectors
  extend self

  # `Write7BitEncodedInt` — the encoding every count and length in a ViewState uses, and the
  # only way to hand-build one. Here rather than in either spec because both need it.
  def e7(n : Int32) : Bytes
    io = IO::Memory.new
    v = n.to_u32
    while v >= 0x80
      io.write_byte(((v & 0x7f) | 0x80).to_u8)
      v >>= 7
    end
    io.write_byte(v.to_u8)
    io.to_slice
  end

  # `AC ED 00 05` + a `java.util.HashMap` with its two declared fields and the `writeObject`
  # annotation that carries one entry — the shape every serialized collection has.
  JAVA_HASHMAP = ("aced0005737200116a6176612e7574696c2e486173684d61700507dac1c31660d10300" \
                  "0246000a6c6f6164466163746f724900097468726573686f6c6478703f400000000000" \
                  "0c770800000010000000017400016b7400017678")
                    .hexbytes

  # The `/wE…` sample every ViewState decoder is tested against:
  # `Pair(Pair("-162691655", Pair(null, [3, Pair(null, [1, Pair(Pair(["Text","Hello World"],
  # null), null)])])), null)`, with no MAC.
  VIEWSTATE_CLASSIC = Base64.decode(
    "/wEPDwUKLTE2MjY5MTY1NQ9kFgICAw9kFgICAQ8PFgIeBFRleHQFC0hlbGxvIFdvcmxkZGRk")

  # `pickle.dumps(x, protocol=4)` where `x.__reduce__` returns `(os.system, ("id",))` — the
  # canonical dangerous pickle, and the one `STACK_GLOBAL` resolution has to name.
  PICKLE_REDUCE = Base64.decode(
    "gASVHQAAAAAAAACMBXBvc2l4lIwGc3lzdGVtlJOUjAJpZJSFlFKULg==")

  # `O:7:"MyClass":3:{s:3:"pub";s:2:"hi";s:13:"\0MyClass\0priv";i:7;s:7:"\0*\0prot";b:1;}`
  # — a public, a private and a protected property, with PHP's name mangling on the wire.
  PHP_OBJECT = %(O:7:"MyClass":3:{s:3:"pub";s:2:"hi";s:13:"\u0000MyClass\u0000priv";i:7;s:7:"\u0000*\u0000prot";b:1;}).to_slice

  # `new ObjectOutputStream(..).writeObject(map)` on OpenJDK 21.0.13, where `map` is a
  # `HashMap<URL, String>` holding `new URL("http://<host>")` (built with a handler that never
  # resolves) with its `hashCode` field set back to -1, mapped to "gori": the URLDNS graph
  # `JavaDeserializationOast.stream` writes. One per host, so the u2 length field is pinned at
  # two values.
  URLDNS_LOOPBACK = (
    "aced0005737200116a6176612e7574696c2e486173684d61700507dac1c31660d10300024600" \
    "0a6c6f6164466163746f724900097468726573686f6c6478703f4000000000000c7708000000" \
    "10000000017372000c6a6176612e6e65742e55524c962537361afce472030007490008686173" \
    "68436f6465490004706f72744c0009617574686f726974797400124c6a6176612f6c616e672f" \
    "537472696e673b4c000466696c6571007e00034c0004686f737471007e00034c000870726f74" \
    "6f636f6c71007e00034c000372656671007e00037870ffffffffffffffff7400093132372e30" \
    "2e302e3174000071007e0005740004687474707078740004676f726978"
  ).hexbytes

  URLDNS_TEST_HOST = (
    "aced0005737200116a6176612e7574696c2e486173684d61700507dac1c31660d10300024600" \
    "0a6c6f6164466163746f724900097468726573686f6c6478703f4000000000000c7708000000" \
    "10000000017372000c6a6176612e6e65742e55524c962537361afce472030007490008686173" \
    "68436f6465490004706f72744c0009617574686f726974797400124c6a6176612f6c616e672f" \
    "537472696e673b4c000466696c6571007e00034c0004686f737471007e00034c000870726f74" \
    "6f636f6c71007e00034c000372656671007e00037870ffffffffffffffff7400146162636465" \
    "666768696a2e676f72692e7465737474000071007e0005740004687474707078740004676f72" \
    "6978"
  ).hexbytes
end
