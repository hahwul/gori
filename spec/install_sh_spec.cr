require "./support/unit"
require "digest/sha256"
require "json"
require "file_utils"

# `docs/static/install.sh`, the `curl | bash` installer, run for real against a stand-in `curl`
# on PATH that serves one fake release from a directory: the API answers 404 (so the release
# redirect names the tag), the asset is a tiny `gori` script, and SHA256SUMS is whatever the
# example puts there — or nothing. What these pin is the integrity contract hosts key on: a
# verified install says `sha256 verified`, and nothing unverified is installed unless asked.
{% unless flag?(:win32) %}
  private INSTALL_SH = File.expand_path(File.join(__DIR__, "..", "docs", "static", "install.sh"))
  private FAKE_TAG   = "v9.9.9"

  private FAKE_CURL = <<-'SH'
    #!/usr/bin/env bash
    # Stand-in for curl: serves $FAKE_RELEASE_DIR. Knows only the calls install.sh makes.
    out=""; head=0; url=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -o) out="$2"; shift 2 ;;
        -w|-H) shift 2 ;;
        -sSI|-I) head=1; shift ;;
        -*) shift ;;
        *) url="$1"; shift ;;
      esac
    done
    case "$url" in
      https://api.github.com/*)
        if [ -n "${FAKE_API_BODY:-}" ]; then printf '%s\n200' "$FAKE_API_BODY"; else printf '{}\n404'; fi; exit 0 ;;
      */releases/latest)
        printf 'HTTP/2 302\r\nlocation: https://github.com/hahwul/gori/releases/tag/%s\r\n\r\n' "$FAKE_TAG"; exit 0 ;;
    esac
    name="${url##*/}"
    file="$FAKE_RELEASE_DIR/$name"
    [ -f "$file" ] || exit 22
    if [ -n "$out" ]; then cp "$file" "$out"; else cat "$file"; fi
    SH

  private def asset_name : String
    {% if flag?(:darwin) %}
      arch = `uname -m`.strip == "arm64" ? "arm64" : "x86_64"
      "gori-#{FAKE_TAG}-osx-#{arch}.tar.gz"
    {% else %}
      arch = `uname -m`.strip.in?("aarch64", "arm64") ? "arm64" : "x86_64"
      "gori-#{FAKE_TAG}-linux-#{arch}"
    {% end %}
  end

  # A release dir holding the asset, and SHA256SUMS per `sums`: :good, :bad, :no_entry or :none.
  private def with_fake_release(sums : Symbol, &)
    root = File.tempname("gori-install-sh")
    rel = File.join(root, "release")
    bin = File.join(root, "bin")
    prefix = File.join(root, "prefix")
    Dir.mkdir_p(rel)
    Dir.mkdir_p(bin)
    stage = File.join(root, "stage")
    Dir.mkdir_p(stage)
    File.write(File.join(stage, "gori"), "#!/bin/sh\necho gori 9.9.9\n")
    File.chmod(File.join(stage, "gori"), 0o755)
    asset = File.join(rel, asset_name)
    if asset_name.ends_with?(".tar.gz")
      Process.run("tar", ["czf", asset, "-C", stage, "gori"]).success?.should be_true
    else
      FileUtils.cp(File.join(stage, "gori"), asset)
    end
    digest = Digest::SHA256.new.file(asset).hexfinal
    case sums
    when :good     then File.write(File.join(rel, "SHA256SUMS"), "#{digest}  #{asset_name}\n")
    when :bad      then File.write(File.join(rel, "SHA256SUMS"), "#{"0" * 64}  #{asset_name}\n")
    when :no_entry then File.write(File.join(rel, "SHA256SUMS"), "#{digest}  some-other-asset\n")
    end
    File.write(File.join(bin, "curl"), FAKE_CURL)
    File.chmod(File.join(bin, "curl"), 0o755)
    begin
      yield rel, bin, prefix
    ensure
      FileUtils.rm_rf(root)
    end
  end

  private def run_installer(rel : String, bin : String, prefix : String, allow : Bool = false,
                            api_body : String? = nil, chdir : String? = nil) : {Int32, String}
    env = {
      "PATH"                => "#{bin}:#{ENV["PATH"]}",
      "FAKE_RELEASE_DIR"    => rel,
      "FAKE_TAG"            => FAKE_TAG,
      "GORI_INSTALL_PREFIX" => prefix,
      "GORI_GITHUB_TOKEN"   => "",
      "GITHUB_TOKEN"        => "",
      "GH_TOKEN"            => "",
    }
    env["GORI_INSTALL_ALLOW_UNVERIFIED"] = "1" if allow
    env["FAKE_API_BODY"] = api_body if api_body
    log = IO::Memory.new
    status = Process.run("bash", [INSTALL_SH], env: env, output: log, error: log, chdir: chdir)
    {status.exit_code, log.to_s}
  end

  private def installed?(prefix : String) : Bool
    File.exists?(File.join(prefix, "bin", "gori"))
  end

  describe "install.sh checksum verification" do
    it "installs a download that matches SHA256SUMS and says sha256 verified" do
      with_fake_release(:good) do |rel, bin, prefix|
        code, said = run_installer(rel, bin, prefix)
        code.should eq(0), said
        said.should contain("gori-install: sha256 verified")
        installed?(prefix).should be_true
      end
    end

    it "refuses a download whose checksum does not match, opt-out or not" do
      with_fake_release(:bad) do |rel, bin, prefix|
        code, said = run_installer(rel, bin, prefix, allow: true)
        code.should_not eq(0)
        said.should contain("checksum mismatch")
        installed?(prefix).should be_false
      end
    end

    it "refuses to install when SHA256SUMS is missing or names nothing for the asset" do
      {:none, :no_entry}.each do |sums|
        with_fake_release(sums) do |rel, bin, prefix|
          code, said = run_installer(rel, bin, prefix)
          code.should_not eq(0), said
          said.should contain("refusing to install an unverified binary")
          said.should contain("GORI_INSTALL_ALLOW_UNVERIFIED=1")
          installed?(prefix).should be_false
        end
      end
    end

    # `python3 -c` imports from the current directory first, and the script runs wherever the
    # person happens to stand: a cloned repository, an extracted archive, /tmp.
    it "runs no json.py from the current directory" do
      pending! "needs python3" unless Process.find_executable("python3")
      with_fake_release(:good) do |rel, bin, prefix|
        here = File.join(rel, "cwd")
        Dir.mkdir_p(here)
        File.write(File.join(here, "json.py"), "open('ran', 'w').close()\n")
        body = {tag_name: FAKE_TAG, assets: [{name: asset_name}, {name: "SHA256SUMS"}]}.to_json
        code, said = run_installer(rel, bin, prefix, api_body: body, chdir: here)
        code.should eq(0), said
        said.should_not contain("404")
        File.exists?(File.join(here, "ran")).should be_false
        installed?(prefix).should be_true
      end
    end

    it "installs unverified only when GORI_INSTALL_ALLOW_UNVERIFIED=1, and says so" do
      with_fake_release(:none) do |rel, bin, prefix|
        code, said = run_installer(rel, bin, prefix, allow: true)
        code.should eq(0), said
        said.should contain("installing UNVERIFIED because GORI_INSTALL_ALLOW_UNVERIFIED=1")
        said.should_not contain("sha256 verified")
        installed?(prefix).should be_true
      end
    end
  end
{% end %}
