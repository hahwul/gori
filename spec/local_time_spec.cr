require "./support/unit"
require "../src/gori/local_time"

# `Time#to_local` raises when the instant plus the local utc offset lands past `Time::MAX`, so a
# stored `created_at` near the far end renders in `TZ=UTC` and raises in `TZ=Asia/Seoul`. Eight
# call sites read `created_at` micros straight into `to_local`, seven of them TUI render paths
# (three failed frames trip the Runner's tick breaker and the process ends) and one a QL `date:`
# filter, which raises while FILTERING. The data half is ordinary: a HAR entry dated
# `9999-12-31T23:59:59.999Z` imports without complaint, and `spec/import/har_stream_spec.cr`
# pins that it is storable.
private FAR_FUTURE = 253_402_300_799_999_000_i64 # 9999-12-31T23:59:59.999Z
private ORDINARY   =   1_700_000_000_123_456_i64 # 2023-11-14T22:13:20.123Z

private def in_zone(tz : String, &)
  Time::Location.local = Time::Location.load(tz)
  yield
ensure
  Time::Location.local = Time::Location.load_local
end

describe Gori::LocalTime do
  # East of UTC is the half that used to raise; west of it never did. Both must answer.
  {"Asia/Seoul", "Europe/Berlin", "UTC", "America/New_York"}.each do |tz|
    it "renders a far-future instant under #{tz}" do
      in_zone(tz) do
        Gori::LocalTime.format(FAR_FUTURE, "%Y-%m-%d").should contain("9999-12-31")
        Gori::LocalTime.at(FAR_FUTURE).should_not be_nil
      end
    end

    it "renders an ordinary instant in local time under #{tz}" do
      in_zone(tz) do
        t = Gori::LocalTime.at(ORDINARY).should_not be_nil
        t.to_unix.should eq(1_700_000_000)
        # Localised, not silently left in UTC: the offset is the zone's own.
        t.offset.should eq(Time::Location.load(tz).lookup(t).offset)
      end
    end
  end

  # A column far past any real date — hand-edited, or a database from another tool — fails in
  # `Time.unix` itself, before any timezone is involved. That reads as the surfaces' em dash
  # rather than taking the frame down.
  it "reads a created_at past the end of Time as the no-value dash" do
    Gori::LocalTime.at(Int64::MAX).should be_nil
    Gori::LocalTime.format(Int64::MAX, "%Y-%m-%d").should eq("—")
    Gori::LocalTime.format(Int64::MAX, "%Y-%m-%d", "").should eq("")
  end

  # A caller that keeps a `Time` (the OAST rows, built while the TUI starts) gets the epoch
  # rather than an ArgumentError that ended gori before any rescue.
  it "reads an unrepresentable instant as the epoch where a Time is required" do
    Gori::LocalTime.instant(Int64::MAX).should eq(Time::UNIX_EPOCH)
    Gori::LocalTime.instant(1_700_000_000_000_000_i64).to_unix.should eq(1_700_000_000)
  end

  # `of` takes a Time that already exists (a file mtime, a session's created_at) and answers
  # the same way: localised where that is representable, the instant itself where it is not.
  it "falls back to the instant itself when the local offset would push it out of range" do
    in_zone("Asia/Seoul") do
      t = Time.unix(FAR_FUTURE // 1_000_000)
      Gori::LocalTime.of(t).to_unix.should eq(t.to_unix)
      Gori::LocalTime.of(Time.unix(1_700_000_000)).to_unix.should eq(1_700_000_000)
    end
  end
end

describe "Gori.iso_micros" do
  it "floors negative fractions and keeps three digits across the epoch" do
    Gori.iso_micros(-1_001_i64).should eq("1969-12-31T23:59:59.998Z")
    Gori.iso_micros(-1_i64).should eq("1969-12-31T23:59:59.999Z")
    Gori.iso_micros(999_i64).should eq("1970-01-01T00:00:00.000Z")
    Gori.iso_micros(1_000_i64).should eq("1970-01-01T00:00:00.001Z")
  end

  it "preserves both calendar boundaries and the fallback just outside them" do
    first = -62_135_596_800_000_000_i64
    Gori.iso_micros(first).should eq("0001-01-01T00:00:00.000Z")
    Gori.iso_micros(first - 1).should eq("—")
    Gori.iso_micros(Int64::MIN).should eq("—")
    Gori.iso_micros(FAR_FUTURE + 999).should eq("9999-12-31T23:59:59.999Z")
    Gori.iso_micros(FAR_FUTURE + 1_000).should eq("—")
  end

  it "spells an instant as RFC 3339 UTC milliseconds, and a far-future one as the dash" do
    Gori.iso_micros(1_700_000_000_123_456_i64).should eq("2023-11-14T22:13:20.123Z")
    Gori.iso_micros(253_402_387_139_000_000_i64).should eq("—") # past year 9999
    Gori.iso_micros(Int64::MAX).should eq("—")
  end
end

describe "Gori::LocalTime.utc" do
  it "formats in UTC and reads an unrepresentable instant as the dash" do
    Gori::LocalTime.utc(0_i64, "%Y-%m-%d %H:%M:%S UTC").should eq("1970-01-01 00:00:00 UTC")
    Gori::LocalTime.utc(Int64::MAX, "%Y").should eq("—")
    Gori::LocalTime.utc(Int64::MIN, "%Y").should eq("—")
  end
end

describe "Gori.iso_micros" do
  it "retains UTC precision at the epoch and both calendar boundaries" do
    Gori.iso_micros(-1_i64).should eq("1969-12-31T23:59:59.999Z")
    Gori.iso_micros(-62_135_596_800_000_000_i64).should eq("0001-01-01T00:00:00.000Z")
    Gori.iso_micros(253_402_300_799_999_999_i64).should eq("9999-12-31T23:59:59.999Z")
    Gori.iso_micros(Int64::MAX).should eq("—")
  end
end
