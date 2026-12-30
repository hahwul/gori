require "../../spec_helper"

private alias MessageEvent = Gori::Probe::Passive::MessageEvent

private def written_out(body : String, param = "e") : {String, Bool}
  event = MessageEvent.read(body, param)
  {event.body.gsub(' ', ""), event.known}
end

describe MessageEvent do
  it "writes out the names a handler gives the parts of its event" do
    {
      %q({var t=e.data;run(t.url)})              => "run(e.data.url)",
      %q({let{type:t,url:u}=e.data;go(t,u)})     => "go(e.data.type,e.data.url)",
      %q({const{data:t,origin:n}=e;n===H&&f(t)}) => "e.origin===H&&f(e.data)",
      %q({var t=JSON.parse(e.data);f(t.a)})      => "f(e.data.a)",
    }.each { |body, part| written_out(body)[0].should contain(part), body }
  end

  it "leaves a name alone that holds something else as well" do
    [%q({var t=e.data;t=other(t);run(t.url)}), %q({let t=e.data;each(function(t){run(t.url)})})]
      .each { |body| written_out(body)[0].should_not contain("run(e.data.url)"), body }
  end

  it "keeps the parentheses of a call and of a condition" do
    written_out("{if (e.data) f(e.data)}")[0].should eq("{if(e.data)f(e.data)}")
  end

  it "is through a handler of nothing but names at once" do
    body = "{#{"var t=e.data;" * 2_000}#{"let{a:b}=e.data;" * 2_000}}"
    Time.measure { MessageEvent.read(body, "e") }.should be < 250.milliseconds
  end
end
