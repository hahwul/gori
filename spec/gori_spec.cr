require "./spec_helper"

describe Gori do
  it "exposes a version" do
    Gori::VERSION.should eq("0.12.0")
  end
end

{% if Fiber.has_constant?(:ExecutionContext) %}
  describe "Spec execution" do
    it "uses the same single scheduler as the application" do
      Fiber::ExecutionContext.default.capacity.should eq(1)
    end
  end
{% end %}
