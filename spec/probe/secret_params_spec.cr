require "../spec_helper"

describe Gori::Probe::SecretParams do
  # A probe that changes one of these is refused before the code under test runs.
  it "knows the values a framework refuses when one byte differs" do
    names = {"_csrf_token", "authenticity_token", "form_key", "form_build_id", "sesskey", "__VIEWSTATE", "__EVENTVALIDATION",
             "javax.faces.ViewState", "registration[_token]", "post[0][_token]"}
    names.each { |name| Gori::Probe::SecretParams.anti_csrf?(name).should be_true, name }
    {"token_type", "form_id", "registration[token_name]", "view", "a]", "[", "tokens[]"}
      .each { |name| Gori::Probe::SecretParams.anti_csrf?(name).should be_false, name }
  end
end
