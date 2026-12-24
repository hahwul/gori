require "./support/unit"
require "../src/gori/disk_space"

describe Gori::DiskSpace do
  it "measures the volume holding a file with spaces in its name" do
    {% unless flag?(:win32) %}
      next unless {"/bin/df", "/usr/bin/df", "/run/current-system/sw/bin/df"}.any? { |p| File::Info.executable?(p) }
    {% end %}
    path = File.join(GORI_TEST_HOME, "disk space test")
    File.write(path, "")
    Gori::DiskSpace.available(path).not_nil!.should be >= 0
  ensure
    File.delete?(path) if path
  end

  it "reads available KiB even with spaces in the device and mount names" do
    Gori::DiskSpace.parse_df("header\nmy disk 2000 300 1500 17% /my drive\n").should eq(1_536_000_i64)
    Gori::DiskSpace.parse_df("header\n/dev/a 100 102 -2 102% /\n").should eq(0_i64)
  end

  it "returns unknown for missing files, malformed output and overflowing counts" do
    Gori::DiskSpace.available(File.join(GORI_TEST_HOME, "no such file")).should be_nil
    Gori::DiskSpace.parse_df("").should be_nil
    Gori::DiskSpace.parse_df("header\n/dev/a 100 10 - 10% /").should be_nil
    Gori::DiskSpace.parse_df("header\n/dev/a 100 10 #{Int64::MAX} 10% /").should be_nil
  end
end
