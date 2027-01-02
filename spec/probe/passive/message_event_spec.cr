require "../../spec_helper"
require "../../support/relative_time"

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

  it "follows a name that is an underscore" do
    {
      "{var _=e.data;go(_)}" => "go(e.data)", "{var _=e.origin;if(_!==A)return}" => "e.origin!==A", "{const{token:_}=e.data;go(_)}" => "go(e.data.token)",
    }.each { |body, part| written_out(body)[0].should contain(part), body }
    written_out("{if(_!==A)return;go(t)}", "{data:t,origin:_}")[0].should contain("$ev.origin!==A")
  end

  it "takes a pattern apart only into names of the handler" do
    ["{({token:a}=e.data,go())}", "{var f=function(){var x=1};({token:a}=e.data,go(a))}", "{x(),{token:a}=e.data}"]
      .each { |body| written_out(body)[0].should contain("{token:a}=e.data"), body }
    {
      "{var x=f(e,{a:1}),{token:a}=e.data;go(a)}" => "go(e.data.token)", "{let a;({token:a}=e.data,go(a))}" => "go(e.data.token)",
      "{for(const{token:a}=e.data;;)go(a)}" => "go(e.data.token)",
    }.each { |body, part| written_out(body)[0].should contain(part), body }
  end

  it "keeps what else a value was asked for" do
    written_out("{const n=e.origin,t=n===A&&e.data;t&&go(t)}")[0].should contain("e.origin===A&&0")
    written_out("{const t=e&&e.data;go(t)}")[0].should_not contain("&&")
  end

  it "is through declarations of nothing at once" do
    read = ->(declarations : String) {
      body = "{let t=e.data;#{declarations}go(t)}"
      -> { MessageEvent.read(body, "e") }
    }
    many, few = read.call("let ," * 10_000), read.call("let ," * 1_250)
    should_take_no_longer(many, than: -> { 8.times { few.call } }) # not from each one to the end
    should_take_no_longer(many, than: read.call("let  " * 10_000)) # nor a name at every comma
  end
end
