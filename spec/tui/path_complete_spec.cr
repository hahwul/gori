require "../support/settings"
require "../../src/gori/tui/path_complete"

include Gori::Tui

# The full sort is a reference for the dropdown's bounded ranking.
private def sorted_matches(names : Array(String), partial : String) : Array(String)
  needle = partial.downcase
  scored = names.compact_map do |name|
    lower = name.downcase
    rank = lower.starts_with?(needle) ? 1_000_000 : Gori::Fuzzy.score(needle, lower)
    {name, rank} if rank
  end
  scored.sort_by! { |(name, rank)| {-rank, name} }.first(PathComplete::CAP).map(&.[0])
end

describe Gori::Tui::PathComplete do
  it "agrees with a full sort across the cutoff and successive edits in one directory" do
    with_wordlist_home do
      Dir.mkdir("notes")
      names = [] of String
      (PathComplete::CAP + 4).times do |i|
        # Early fuzzy hits can fill the dropdown before later, better matches.
        names << "A-calendar-#{i}" << "Calendar-#{i}" << "calendar-extra-#{i}" << "일정-#{i}"
      end
      names.concat(%w[weekly-calendar yearly-calendar CaLendars Café Z-calendar Zulu])
      names.reverse_each { |name| File.touch(File.join("notes", name)) }
      # Compare the spellings returned by the filesystem, including Unicode normalization.
      names = Dir.children("notes")
      pc = PathComplete.new
      ["", "cal", "CalENdar-E", "cld", "z", "일정", "É", "no-such-name", "a", "cal", ""].each do |partial|
        pc.refresh("notes/#{partial}")
        expected = sorted_matches(names, partial)
        pc.entries.map(&.label).should eq(expected), partial
        pc.open?.should eq(!expected.empty?)
        if expected.empty?
          pc.accept.should be_nil
        else
          pc.accept.should eq({"notes/#{expected.first}", false})
          pc.move(expected.size - 1)
          pc.accept.should eq({"notes/#{expected.last}", false})
        end
      end
    end
  end

  it "keeps directory checks live when reusing a matched name" do
    with_wordlist_home do
      File.touch("Calendar")
      pc = PathComplete.new
      pc.refresh("./ca")
      pc.accept.should eq({"./Calendar", false})
      File.delete("Calendar")
      Dir.mkdir("Calendar")
      pc.refresh("./ca")
      pc.accept.should eq({"./Calendar/", true})
    end
  end

  it "merges both sources before applying the final limit to a bare filename" do
    with_wordlist_home do |catalog|
      Dir.mkdir_p(catalog)
      PathComplete::CAP.times { |i| File.touch("A-plan-#{i}.md") }
      File.touch("plan.md")
      File.touch(File.join(catalog, "plan.md"))
      pc = PathComplete.new
      pc.refresh("plan")
      pc.entries.size.should eq(PathComplete::CAP)
      pc.accept.should eq({"plan.md", false})
      pc.move(1)
      pc.accept.should eq({File.expand_path("plan.md", catalog), false})
    end
  end
end
