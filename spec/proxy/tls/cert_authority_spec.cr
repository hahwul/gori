require "../../spec_helper"
require "base64"
require "socket"
require "file_utils"

private def with_ca_dir(&)
  dir = File.tempname("gori-ca")
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir) if Dir.exists?(dir)
  end
end

# A spawned fiber's result, or a failure instead of a hung suite if it never arrives.
private def receive_within(ch : Channel(T), wait = 5.seconds) : T forall T
  select
  when v = ch.receive then v
  when timeout(wait) then fail "no result within #{wait}"
  end
end

private def mode_of(path : String) : Int32
  (File.info(path).permissions.value & 0o777).to_i
end

describe Gori::Proxy::Tls::CertAuthority do
  # `--ca-dir` is an operator-named path, so the CA dir gets the same ownership rule as
  # `--config` (#466): 0700 for one gori CREATES, never a chmod on one it FINDS. What keeps
  # the secret secret is the key file's own mode, pinned by the group below.
  describe "the CA directory it was pointed at" do
    before_each { posix_only!("POSIX mode bits") }

    it "creates a missing one at 0700" do
      with_ca_dir do |dir|
        Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
        mode_of(dir).should eq(0o700)
      end
    end

    it "leaves a pre-existing one's mode alone" do
      with_ca_dir do |dir|
        Dir.mkdir_p(dir)
        File.chmod(dir, 0o755) # a shared checkout / dotfiles dir the operator named
        Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
        mode_of(dir).should eq(0o755)
      end
    end

    it "leaves it alone when regenerate! re-establishes it too" do
      with_ca_dir do |dir|
        Dir.mkdir_p(dir)
        File.chmod(dir, 0o755)
        ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
        ca.regenerate!
        mode_of(dir).should eq(0o755)
        mode_of(File.join(dir, "root.key.pem")).should eq(0o600) # the file still is protected
      end
    end
  end

  describe "the root private key's mode" do
    before_each { posix_only!("POSIX mode bits") }

    it "is 0600 even when the CA dir is world-traversable" do
      with_ca_dir do |dir|
        Dir.mkdir_p(dir)
        File.chmod(dir, 0o755)
        Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
        mode_of(File.join(dir, "root.key.pem")).should eq(0o600)
        mode_of(File.join(dir, "root.crt.pem")).should_not eq(0o600) # the cert is public
      end
    end

    # The write is the only moment the mode was ever set, so a key that got loose any other
    # way — a pre-0600 gori, a restore that dropped the mode, a crash between fopen and the
    # old post-write chmod — stayed loose for good. Every load re-asserts it now.
    it "is re-tightened on load when it was left readable" do
      with_ca_dir do |dir|
        Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
        key = File.join(dir, "root.key.pem")
        File.chmod(key, 0o644)
        Gori::Proxy::Tls::CertAuthority.load_or_create(dir) # a plain reload, no minting
        mode_of(key).should eq(0o600)
      end
    end

    # fopen() inside BIO_new_file creates at the umask default, so the mode has to be set
    # BEFORE the key bytes go in — never chmod'd after.
    it "is 0600 from creation, not from a chmod after the bytes land" do
      with_ca_dir do |dir|
        Dir.mkdir_p(dir)
        path = File.join(dir, "written.key.pem")
        Gori::Proxy::Tls::KeyPair.generate_ec.write_pem(path)
        mode_of(path).should eq(0o600)
        File.read(path).should contain("PRIVATE KEY") # and it really wrote the key
      end
    end

    # `perm:` applies only to a file the open CREATES: a `.tmp` left by a crashed write would
    # otherwise keep 0644 and carry it through install!'s rename onto the live key path.
    it "tightens a leftover temp file rather than inheriting its mode" do
      with_ca_dir do |dir|
        Dir.mkdir_p(dir)
        stale = File.join(dir, "root.key.pem.tmp")
        File.write(stale, "leftover")
        File.chmod(stale, 0o644)
        ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
        ca.regenerate! # stages through exactly that path, then renames
        mode_of(File.join(dir, "root.key.pem")).should eq(0o600)
      end
    end
  end

  it "generates and persists a root CA on first run" do
    with_ca_dir do |dir|
      Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
      File.exists?(File.join(dir, "root.crt.pem")).should be_true
      File.exists?(File.join(dir, "root.key.pem")).should be_true
      Gori::Proxy::Tls::CertAuthority.load_or_create(dir).ca_cert_pem.should contain("BEGIN CERTIFICATE")
    end
  end

  it "reuses the same root CA across reloads (idempotent)" do
    with_ca_dir do |dir|
      pem1 = Gori::Proxy::Tls::CertAuthority.load_or_create(dir).ca_cert_pem
      pem2 = Gori::Proxy::Tls::CertAuthority.load_or_create(dir).ca_cert_pem
      pem2.should eq(pem1) # not regenerated
    end
  end

  # Regression: `File.exists?(cert) && File.exists?(key)` collapsed "neither exists" (fine,
  # first run) and "exactly one exists" (a broken pair — partial restore, an accidental `rm`,
  # a disk fault) into the SAME else-branch, which silently minted and installed a brand-new
  # root over the survivor: a different keypair, a different serial, a different fingerprint,
  # reported as full success. An operator (or their whole team) who already trusted the old
  # root got a new one out from under them with no signal anything changed.
  describe "a broken pair (exactly one of cert/key survives)" do
    it "refuses (does not silently mint) when the cert survives but the key is gone" do
      with_ca_dir do |dir|
        ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir) # mint a real pair first
        original_pem = ca.ca_cert_pem
        File.delete(File.join(dir, "root.key.pem")) # simulate the lost/corrupted key

        expect_raises(Gori::Error, /root\.crt\.pem.*root\.key\.pem.*missing/) do
          Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
        end

        # The survivor must be untouched — no silent regeneration happened.
        File.read(File.join(dir, "root.crt.pem")).should eq(original_pem)
        File.exists?(File.join(dir, "root.key.pem")).should be_false
      end
    end

    it "refuses (does not silently mint) when the key survives but the cert is gone" do
      with_ca_dir do |dir|
        Gori::Proxy::Tls::CertAuthority.load_or_create(dir) # mint a real pair first
        key_bytes = File.read(File.join(dir, "root.key.pem"))
        File.delete(File.join(dir, "root.crt.pem")) # simulate the lost/corrupted cert

        expect_raises(Gori::Error, /root\.key\.pem.*root\.crt\.pem.*missing/) do
          Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
        end

        # The survivor must be untouched — no silent regeneration happened.
        File.read(File.join(dir, "root.key.pem")).should eq(key_bytes)
        File.exists?(File.join(dir, "root.crt.pem")).should be_false
      end
    end

    it "still succeeds silently on a genuine first run (neither file exists)" do
      with_ca_dir do |dir|
        Gori::Proxy::Tls::CertAuthority.load_or_create(dir) # must not raise
        File.exists?(File.join(dir, "root.crt.pem")).should be_true
        File.exists?(File.join(dir, "root.key.pem")).should be_true
      end
    end

    it "still loads a healthy existing pair unchanged (complement of the broken-pair guard)" do
      with_ca_dir do |dir|
        pem1 = Gori::Proxy::Tls::CertAuthority.load_or_create(dir).ca_cert_pem
        pem2 = Gori::Proxy::Tls::CertAuthority.load_or_create(dir).ca_cert_pem
        pem2.should eq(pem1) # both files present → load, not raise, not regenerate
      end
    end

    it "still lets `regenerate!` deliberately replace a healthy pair" do
      with_ca_dir do |dir|
        ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
        before = ca.ca_cert_pem
        ca.regenerate!
        ca.ca_cert_pem.should_not eq(before) # deliberate swap still works
      end
    end
  end

  # The PEM used to be File.read off disk while the DER, the SPKI pin and every signature came
  # from the in-memory root. `gori ca regenerate` from another shell (which tells the operator
  # running instances keep the old CA) then made the self-serve page hand out a PEM of a root
  # this process never signs with; deleting the file made the page raise.
  describe "the root PEM it hands out" do
    it "is byte-identical to the file it wrote" do
      with_ca_dir do |dir|
        ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
        ca.ca_cert_pem.should eq(File.read(ca.ca_cert_path))
      end
    end

    it "stays the root this process signs with after another process rewrites the dir" do
      with_ca_dir do |dir|
        ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
        live = ca.ca_cert_pem
        Gori::Proxy::Tls::CertAuthority.regenerate_at(dir) # `gori ca regenerate` elsewhere
        File.read(ca.ca_cert_path).should_not eq(live)
        ca.ca_cert_pem.should eq(live)
        Base64.decode(ca.ca_cert_pem.lines.reject(&.starts_with?("-----")).join).should eq(ca.ca_cert_der)
      end
    end

    it "survives the file being deleted underneath it" do
      with_ca_dir do |dir|
        ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
        live = ca.ca_cert_pem
        File.delete(ca.ca_cert_path)
        ca.ca_cert_pem.should eq(live)
      end
    end

    it "tracks an in-process regenerate!" do
      with_ca_dir do |dir|
        ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
        ca.regenerate!
        ca.ca_cert_pem.should eq(File.read(ca.ca_cert_path))
      end
    end
  end

  # Every gori process shares the CA dir. Two first runs used to interleave their cert and key
  # writes — leaving one's cert beside the other's key — and a load landing mid-write read a
  # lone cert and refused to start. Both now wait on an flock of the directory (on Windows, of a
  # lock file in it: `open_dir_lock`).
  describe "the CA directory lock" do
    it "makes a first run wait for another process holding the dir" do
      with_ca_dir do |dir|
        Dir.mkdir_p(dir)
        holder = Gori::Proxy::Tls::CertAuthority.open_dir_lock(dir)
        begin
          holder.flock_exclusive
          done = Channel(Gori::Proxy::Tls::CertAuthority | Exception).new(1)
          spawn do
            done.send(Gori::Proxy::Tls::CertAuthority.load_or_create(dir))
          rescue ex
            done.send(ex)
          end
          sleep 250.milliseconds # several of flock's 100 ms retries
          File.exists?(File.join(dir, "root.crt.pem")).should be_false
          holder.flock_unlock
          case ca = receive_within(done)
          when Exception then raise ca
          else                ca.key_matches_cert?.should be_true
          end
        ensure
          holder.close
        end
      end
    end

    it "makes a rotation wait too, and is not held after it returns" do
      with_ca_dir do |dir|
        ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
        before = File.read(ca.ca_cert_path)
        holder = Gori::Proxy::Tls::CertAuthority.open_dir_lock(dir)
        begin
          holder.flock_exclusive
          done = Channel(Exception?).new(1)
          spawn do
            ca.regenerate!
            done.send(nil)
          rescue ex
            done.send(ex)
          end
          sleep 250.milliseconds
          File.read(ca.ca_cert_path).should eq(before)
          holder.flock_unlock
          if ex = receive_within(done)
            raise ex
          end
          File.read(ca.ca_cert_path).should_not eq(before)
          # Released: a non-blocking take succeeds rather than raising "already locked".
          holder.flock_exclusive(blocking: false)
        ensure
          holder.close
        end
      end
    end
  end

  it "exports the root CA as DER matching its PEM body" do
    with_ca_dir do |dir|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
      der = ca.ca_cert_der
      der.empty?.should be_false
      der[0].should eq(0x30_u8) # ASN.1 SEQUENCE tag — a well-formed DER cert

      # PEM is base64(DER) inside the armor lines — decoding the body must reproduce the DER.
      b64 = ca.ca_cert_pem.lines.reject(&.starts_with?("-----")).join
      Base64.decode(b64).should eq(der)
    end
  end

  it "mints a leaf that a client verifies against the CA over a real handshake" do
    with_ca_dir do |dir|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
      server_ctx = ca.context_for("localhost")

      # client trusts the CA via its in-memory X509_STORE
      client_ctx = OpenSSL::SSL::Context::Client.new
      ca_cert = Gori::Proxy::Tls::Cert.read_pem(File.join(dir, "root.crt.pem"))
      store = LibSSL.ssl_ctx_get_cert_store(client_ctx.to_unsafe)
      LibCrypto.x509_store_add_cert(store, ca_cert.handle).should eq(1)

      tcp_server = TCPServer.new("127.0.0.1", 0)
      port = tcp_server.local_address.port
      result = Channel(String).new

      spawn do
        conn = tcp_server.accept
        ssl = OpenSSL::SSL::Socket::Server.new(conn, server_ctx, sync_close: true)
        ssl.puts(ssl.gets)
        ssl.flush
        ssl.close
      rescue ex
        result.send("server-error: #{ex.message}")
      end

      spawn do
        tcp = TCPSocket.new("127.0.0.1", port)
        ssl = OpenSSL::SSL::Socket::Client.new(tcp, context: client_ctx, sync_close: true, hostname: "localhost")
        ssl.puts("ping")
        ssl.flush
        echo = ssl.gets
        ssl.close
        result.send("ok: #{echo}")
      rescue ex
        result.send("client-error: #{ex.class}: #{ex.message}")
      end

      result.receive.should eq("ok: ping") # full chain + hostname verification passed
    end
  end

  it "mints a >64-byte-hostname leaf with an empty subject and a CRITICAL SAN" do
    with_ca_dir do |dir|
      Dir.mkdir_p(dir)
      ca_cert, ca_key = Gori::Proxy::Tls::CertBuilder.build_root("gori test CA")
      # 72 bytes, each DNS label <=63: valid host, but past OpenSSL's 64-byte CN cap.
      long_host = ("a" * 60) + ".example.com"
      leaf, _ = Gori::Proxy::Tls::CertBuilder.build_leaf(long_host, ca_cert, ca_key)
      path = File.join(dir, "leaf.pem")
      leaf.write_pem(path)

      subject = `openssl x509 -in #{path} -noout -subject`
      san = `openssl x509 -in #{path} -noout -ext subjectAltName`

      subject.should_not contain("CN")                         # CN dropped silently before → now skipped cleanly
      san.should contain(long_host)                            # host still verifiable via the SAN
      san.should match(/Subject Alternative Name:\s*critical/) # RFC 5280 §4.2.1.6 (empty subject)
    end
  end

  it "keeps the CN and a non-critical SAN for a hostname within the 64-byte cap" do
    with_ca_dir do |dir|
      Dir.mkdir_p(dir)
      ca_cert, ca_key = Gori::Proxy::Tls::CertBuilder.build_root("gori test CA")
      leaf, _ = Gori::Proxy::Tls::CertBuilder.build_leaf("api.example.com", ca_cert, ca_key)
      path = File.join(dir, "leaf.pem")
      leaf.write_pem(path)

      subject = `openssl x509 -in #{path} -noout -subject`
      san = `openssl x509 -in #{path} -noout -ext subjectAltName`

      subject.should contain("api.example.com") # CN present (fits the cap)
      san.should contain("api.example.com")
      san.should_not match(/Subject Alternative Name:\s*critical/)
    end
  end

  it "computes the CA SubjectPublicKeyInfo SHA-256 pin (base64) for browser trust" do
    with_ca_dir do |dir|
      spki = Gori::Proxy::Tls::CertAuthority.load_or_create(dir).spki_sha256_base64
      Base64.decode(spki).size.should eq(32) # a SHA-256 digest
      # deterministic across reloads of the same persisted CA
      Gori::Proxy::Tls::CertAuthority.load_or_create(dir).spki_sha256_base64.should eq(spki)
      # `gori run browser` pins from the cert file alone, and must pin the same key (#1594)
      Gori::Proxy::Tls::Cert.read_pem(File.join(dir, Gori::Proxy::Tls::CertAuthority::CA_CERT_FILE))
        .spki_sha256_base64.should eq(spki)
    end
  end

  it "serves the leaf with the root appended to the chain (for SPKI pinning)" do
    with_ca_dir do |dir|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
      server_ctx = ca.context_for("example.test")
      client_ctx = OpenSSL::SSL::Context::Client.new
      ca_cert = Gori::Proxy::Tls::Cert.read_pem(File.join(dir, "root.crt.pem"))
      store = LibSSL.ssl_ctx_get_cert_store(client_ctx.to_unsafe)
      LibCrypto.x509_store_add_cert(store, ca_cert.handle)

      tcp_server = TCPServer.new("127.0.0.1", 0)
      port = tcp_server.local_address.port
      result = Channel(String).new

      spawn do
        conn = tcp_server.accept
        ssl = OpenSSL::SSL::Socket::Server.new(conn, server_ctx, sync_close: true)
        ssl.puts(ssl.gets)
        ssl.flush
        ssl.close
      rescue ex
        result.send("server-error: #{ex.message}")
      end

      spawn do
        tcp = TCPSocket.new("127.0.0.1", port)
        ssl = OpenSSL::SSL::Socket::Client.new(tcp, context: client_ctx, sync_close: true, hostname: "example.test")
        ssl.puts("ping")
        ssl.flush
        echo = ssl.gets
        # peer_certificate is the leaf; the chain also carrying the root is what
        # lets a browser's --ignore-certificate-errors-spki-list match. Verifying
        # the handshake still succeeds proves the appended root didn't break it.
        ssl.close
        result.send("ok: #{echo}")
      rescue ex
        result.send("client-error: #{ex.class}: #{ex.message}")
      end

      result.receive.should eq("ok: ping")
    end
  end

  it "mints an IP-literal leaf a client verifies by IP (iPAddress SAN, not DNS)" do
    with_ca_dir do |dir|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
      server_ctx = ca.context_for("127.0.0.1")

      client_ctx = OpenSSL::SSL::Context::Client.new
      ca_cert = Gori::Proxy::Tls::Cert.read_pem(File.join(dir, "root.crt.pem"))
      store = LibSSL.ssl_ctx_get_cert_store(client_ctx.to_unsafe)
      LibCrypto.x509_store_add_cert(store, ca_cert.handle)

      tcp_server = TCPServer.new("127.0.0.1", 0)
      port = tcp_server.local_address.port
      result = Channel(String).new

      spawn do
        conn = tcp_server.accept
        ssl = OpenSSL::SSL::Socket::Server.new(conn, server_ctx, sync_close: true)
        ssl.puts(ssl.gets)
        ssl.flush
        ssl.close
      rescue ex
        result.send("server-error: #{ex.message}")
      end

      spawn do
        tcp = TCPSocket.new("127.0.0.1", port)
        # hostname "127.0.0.1" → OpenSSL verifies the literal IP against the
        # iPAddress SAN. A DNS:127.0.0.1 SAN (the old bug) fails this, exactly like
        # curl rejected it with "subjectAltName does not match ipv4 address".
        ssl = OpenSSL::SSL::Socket::Client.new(tcp, context: client_ctx, sync_close: true, hostname: "127.0.0.1")
        ssl.puts("ping")
        ssl.flush
        echo = ssl.gets
        ssl.close
        result.send("ok: #{echo}")
      rescue ex
        result.send("client-error: #{ex.class}: #{ex.message}")
      end

      result.receive.should eq("ok: ping")
    end
  end

  it "does not abort the handshake for a non-canonical (zero-padded) IP authority" do
    with_ca_dir do |dir|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
      # OpenSSL's IP-SAN parser rejects "01.02.03.04"; minting must fall back to a
      # DNS SAN — context_for would raise Gori::Error out of CertBuilder.add_ext under
      # the old lenient ipv4?, failing this test.
      ctx = ca.context_for("01.02.03.04")
      ctx.should be_a(OpenSSL::SSL::Context::Server)
    end
  end

  it "caches the context per host" do
    with_ca_dir do |dir|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
      ca.context_for("a.test").should be(ca.context_for("a.test")) # same object
      ca.context_for("b.test").should_not be(ca.context_for("a.test"))
    end
  end

  # #825: QUIC installs the leaf on one handshake (`Quic::Tls.install_leaf`) instead of
  # picking a per-host context, so it asks for the certificate and key themselves.
  it "hands out the leaf itself, and it is the one the h2 context for that host presents" do
    with_ca_dir do |dir|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
      cert, key = ca.leaf_for("quic.test")
      again, same_key = ca.leaf_for("quic.test")
      again.should be(cert) # cached: minted once
      same_key.should be(key)
      other, _ = ca.leaf_for("other.test")
      other.should_not be(cert)
      # One entry per host across both transports: asking for the context does not mint a
      # second certificate for a host the QUIC listener already answered for.
      ca.context_for("quic.test")
      ca.leaf_for("quic.test")[0].should be(cert)
    end
  end

  it "counts a leaf asked for by QUIC as a use, so it is not the next one evicted" do
    with_ca_dir do |dir|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
      max = Gori::Proxy::Tls::CertAuthority::MAX_LEAVES
      first, _ = ca.leaf_for("h0.test")
      (1...max).each { |i| ca.leaf_for("h#{i}.test") }
      ca.leaf_for("h0.test")[0].should be(first) # bumped
      ca.leaf_for("h#{max}.test")                # evicts h1, the oldest now
      ca.leaf_for("h0.test")[0].should be(first)
    end
  end

  it "holds MAX_LEAVES hosts and evicts the least recently used past that" do
    with_ca_dir do |dir|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
      max = Gori::Proxy::Tls::CertAuthority::MAX_LEAVES
      built = (0...max).map { |i| ca.context_for("h#{i}.test") }
      ca.context_for("h0.test").should be(built[0]) # exactly at the cap: nothing evicted
      ca.context_for("h#{max}.test")                # one past it evicts the oldest: h1, as h0 was just bumped
      ca.context_for("h0.test").should be(built[0])
      ca.context_for("h#{max - 1}.test").should be(built[max - 1])
      ca.context_for("h1.test").should_not be(built[1]) # rebuilt
    end
  end

  it "regenerates a fresh root in place — persisted, leaf cache dropped, key 0600" do
    with_ca_dir do |dir|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
      old_pem = ca.ca_cert_pem
      old_spki = ca.spki_sha256_base64
      old_leaf = ca.context_for("a.test") # warm the per-host cache

      ca.regenerate!

      ca.ca_cert_pem.should_not eq(old_pem)            # a brand-new root identity
      ca.spki_sha256_base64.should_not eq(old_spki)    # new key → new SPKI pin
      ca.context_for("a.test").should_not be(old_leaf) # stale leaf evicted
      # The swap is persisted: a reload reads the NEW root, not the old one.
      Gori::Proxy::Tls::CertAuthority.load_or_create(dir).ca_cert_pem.should eq(ca.ca_cert_pem)
      File.info(File.join(dir, "root.key.pem")).permissions.value.should eq(0o600) unless {{ flag?(:win32) }}
    end
  end

  it "recreates the CA dir if it was removed at runtime before regenerating" do
    with_ca_dir do |dir|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
      FileUtils.rm_rf(dir) # the dir disappears out from under the live CA
      ca.regenerate!       # must re-establish it (parity with load_or_create), not crash
      File.exists?(File.join(dir, "root.crt.pem")).should be_true
      File.exists?(File.join(dir, "root.key.pem")).should be_true
    end
  end

  it "mints a leaf under the NEW root after regeneration" do
    with_ca_dir do |dir|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
      ca.regenerate!
      server_ctx = ca.context_for("localhost")

      # client trusts ONLY the regenerated root (read fresh off disk)
      client_ctx = OpenSSL::SSL::Context::Client.new
      ca_cert = Gori::Proxy::Tls::Cert.read_pem(File.join(dir, "root.crt.pem"))
      store = LibSSL.ssl_ctx_get_cert_store(client_ctx.to_unsafe)
      LibCrypto.x509_store_add_cert(store, ca_cert.handle).should eq(1)

      tcp_server = TCPServer.new("127.0.0.1", 0)
      port = tcp_server.local_address.port
      result = Channel(String).new

      spawn do
        conn = tcp_server.accept
        ssl = OpenSSL::SSL::Socket::Server.new(conn, server_ctx, sync_close: true)
        ssl.puts(ssl.gets)
        ssl.flush
        ssl.close
      rescue ex
        result.send("server-error: #{ex.message}")
      end

      spawn do
        tcp = TCPSocket.new("127.0.0.1", port)
        ssl = OpenSSL::SSL::Socket::Client.new(tcp, context: client_ctx, sync_close: true, hostname: "localhost")
        ssl.puts("ping")
        ssl.flush
        echo = ssl.gets
        ssl.close
        result.send("ok: #{echo}")
      rescue ex
        result.send("client-error: #{ex.class}: #{ex.message}")
      end

      result.receive.should eq("ok: ping") # the new leaf chains to the new root
    end
  end
end
