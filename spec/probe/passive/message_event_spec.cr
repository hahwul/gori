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

  it "keeps what a name from outside of the handler is given" do
    [%q({token=e.data.token}), %q({n=e.data,r()}), %q({try{state=JSON.parse(e.data)}catch(x){}}), %q({for(var i=0;;);n=e.data})]
      .each { |body| written_out(body)[0].should contain("e.data"), body }
    # In one list with others, and over two lines.
    {
      %q({var a=f(1,2),t=e.data;run(t)})       => "run(e.data)",
      %q({var t,n=e.origin;t=e.data;run(t,n)}) => "run(e.data,e.origin)",
      "{const a = 1,\n t = e.data;\n run(t)}"  => "run(e.data)",
    }.each { |body, part| written_out(body)[0].should contain(part), body }
  end

  it "says when a part of a pattern could not be followed" do
    {
      "{data:t,origin:n}" => true, "{data:{type:t}}" => true, "{data:{type:t,...r}}" => false,
      "{data:[t,n]}" => false, "{data:{a:{b:t}}}" => false,
    }.each { |param, known| {param, written_out("{t===1&&f()}", param)[1]}.should eq({param, known}) }
  end
end
