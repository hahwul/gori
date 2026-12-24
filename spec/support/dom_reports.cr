# Wait until `hooks` stored `count` page reports in all and has none left to look at. A report is
# stored by a fiber of its own, after the page got its answer.
def await_reports(hooks : Gori::Dom::Hooks, count : Int) : Nil
  deadline = Time.instant + 5.seconds
  until hooks.reports >= count && !hooks.@storing
    raise "#{hooks.reports} of #{count} page reports stored after 5 s" if Time.instant > deadline
    sleep 1.millisecond
  end
end
