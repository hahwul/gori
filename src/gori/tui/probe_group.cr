require "../store"

module Gori::Tui
  # What the Probe findings list folds on (Display… → Group by).
  enum ProbeGrouping
    Check # a check code seen on 2+ hosts is one row, its hosts beneath
    Site  # every host is one row, its findings beneath
    Off   # one row per finding

    # The next value of the Display… row, wrapping.
    def next : ProbeGrouping
      case self
      in .check? then Site
      in .site?  then Off
      in .off?   then Check
      end
    end

    # What a finding is folded under; nil when nothing folds. A site is the exact host in any
    # letter case, as the store's by-host dismiss matches it: no port, and no guess at a
    # registrable domain.
    def key(f : Store::ProbeIssueRow) : String?
      case self
      in .check? then f.code
      in .site?  then f.host.downcase
      in .off?   then nil
      end
    end

    # `ExecContext#menu_state`'s word: the grouping, or the `off` every toggle draws as ○.
    def label : String
      to_s.downcase
    end
  end

  # One row of the Probe findings list. The store keeps one finding per (check code, host), so
  # a check that fires on ten hosts was ten rows saying the same thing. Grouped by check, a
  # code on 2+ hosts folds into one GROUP row; grouped by site, each host does. Its member rows
  # are drawn under it only while it is expanded. A view projection only: MCP `probe_issues`
  # and `gori run probe` read the store and never see it.
  struct ProbeRow
    # A member row's own finding, or a group's first (highest-ranked) member.
    getter issue : Store::ProbeIssueRow
    # Every member of a GROUP row, in list order; nil on a finding's own row.
    getter members : Array(Store::ProbeIssueRow)?
    # A finding drawn under its expanded group.
    getter? child : Bool

    def initialize(@issue : Store::ProbeIssueRow, @members : Array(Store::ProbeIssueRow)? = nil, @child : Bool = false)
    end

    # How the UI names a host, one the store holds as "" included.
    def self.site_label(host : String) : String
      host.presence || "(no host)"
    end

    def group? : Bool
      !@members.nil?
    end

    # A group's highest severity; a finding's own.
    def severity : Store::Severity
      @members.try(&.max_of(&.severity)) || @issue.severity
    end

    # The `×N` the row draws: a finding's affected-URL count, summed over a group's members.
    def affected_count : Int32
      @members.try(&.sum(&.affected_count)) || @issue.affected_count
    end

    # The findings in the order the list shows them, which the drill-in's step and rail walk
    # too. By site they are regrouped so a site's findings are adjacent: worst site first, then
    # by name, so a live hit (which moves `last_seen`) does not reshuffle sites of equal
    # severity. Any other grouping keeps the store's triage order.
    def self.order(findings : Array(Store::ProbeIssueRow), by : ProbeGrouping) : Array(Store::ProbeIssueRow)
      return findings unless by.site?
      sites = findings.group_by(&.host.downcase).to_a
      sites.sort_by! { |(host, members)| {-members.max_of(&.severity.value), host} }
      sites.flat_map(&.[1])
    end

    # The findings as list rows: one per finding with grouping off, else each group folded at
    # its first member's place, with its members beneath while `expanded` holds its key. Built
    # from the FILTERED findings, so a group's count is what survived the lenses and the query.
    # A check on one host stays a plain row; a site always folds, so every top row is a site.
    def self.build(findings : Array(Store::ProbeIssueRow), by : ProbeGrouping, expanded : Set(String)) : Array(ProbeRow)
      return findings.map { |f| new(f) } if by.off?
      groups = findings.group_by { |f| by.key(f) }
      rows = [] of ProbeRow
      findings.each do |f|
        members = groups[key = by.key(f)]
        next rows << new(f) if members.size < 2 && !by.site?
        next unless members.first.id == f.id
        rows << new(f, members)
        members.each { |m| rows << new(m, child: true) } if key && expanded.includes?(key)
      end
      rows
    end
  end
end
