require "../../spec_helper"
require "../../support/probe_harness"

private LOW  = Gori::Store::Severity::Low
private INFO = Gori::Store::Severity::Info

private def listed(store, body : String, *, status = 400, type = "application/json")
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} Bad\r\nContent-Type: #{type}\r\n\r\n", status: status, content_type: type, body: body, method: "POST", target: "/api/users")
  probe_check(Gori::Probe::Passive::ErrorListsFields.new, detail).map { |d| {d.severity, d.evidence} }
end

private def message(text : String) : String
  {message: text}.to_json
end

describe Gori::Probe::Passive::ErrorListsFields do
  it "does not take a sent value of two words for a name of the list" do
    with_store do |store|
      listed(store, message("role must be one of the following values: admin, user, Password Hunter22")).should eq([{LOW, "class-validator or yup: admin/user"}])
      listed(store, %("role" must be one of [admin, user, Hunter22 with, secret Foo), type: "text/plain").should eq([{LOW, "Joi: admin/user"}])
    end
  end

  it "reads scopes, names of two words, and past an empty or numeric value" do
    with_store do |store|
      {"x must be one of the following values: users:read, users:write, admin:org" => "class-validator or yup: admin:org/users:read/users:write",
       "x must be one of the following values: user, Team Lead, admin"             => "class-validator or yup: admin/user/Team Lead",
       "x must be one of the following values: 1, user, admin"                     => "class-validator or yup: admin/user",
       %("role" must be one of [, user, admin])                                    => "Joi: admin/user",
       "Invalid enum value. Expected '' | 'user' | 'admin', received 'hunter22'"   => "Zod: admin/user"}.each do |text, evidence|
        listed(store, message(text)).should eq([{LOW, evidence}]), text
      end
      # What was sent is not part of the list, whatever it looks like.
      listed(store, message("Invalid enum value. Expected 'a' | 'b', received 'Hunter22'")).should eq([{INFO, "Zod: a/b"}])
      listed(store, message("x must be one of the following values: a, b. Please ask the admin")).should be_empty
    end
  end

  it "keeps the list worth most when an answer has several" do
    with_store do |store|
      role = "role must be one of the following values: user, admin"
      {"type must be one of the following values: 1, 2, 3", "order must be one of the following values: asc, desc"}.each do |other|
        listed(store, {message: [other, role]}.to_json).should eq([{LOW, "class-validator or yup: admin/user"}]), other
      end
    end
  end

  it "reads Pydantic's text and a printed ajv error" do
    with_store do |store|
      {"Input should be 'user' or 'admin' [type=enum, input_value='x', input_type=str]" => "Pydantic: admin/user",
       "Input should be 'user', 'guest' or 'admin' [type=enum]"                         => "Pydantic: admin/user/guest",
       "enumeration member; permitted: 'user', 'admin' (type=type_error.enum; x=[1])"   => "Pydantic: admin/user"}.each do |text, evidence|
        listed(store, message(text)).should eq([{LOW, evidence}]), text
      end
      listed(store, %({"allowedValues": [\n  "user",\n  "ROLE_ADMIN"\n]})).should eq([{LOW, "ajv: ROLE_ADMIN/user"}])
    end
  end

  it "does not take a word that holds another for a right" do
    with_store do |store|
      {"credit_card, paypal", "unverified, verified", "administrative_area, city", "homeowner, renter", "root_cause, symptom"}.each do |values|
        listed(store, message("type must be one of the following values: #{values}")).first[0].should eq(INFO), values
      end
    end
  end

  it "flags the fields of a model" do
    with_store do |store|
      jackson = %(Unrecognized field "x" (class com.acme.User), not marked as ignorable (3 known properties: "email", "name", "creditLimit"]))
      listed(store, message(jackson)).should eq([{LOW, "Jackson: creditLimit/email/name"}])
      listed(store, jackson, type: "text/plain").should eq([{LOW, "Jackson: creditLimit/email/name"}])
      django = "Cannot resolve keyword 'x' into field. Choices are: email, id, is_staff, password"
      listed(store, message(django), status: 500).should eq([{LOW, "Django: is_staff/email/id/password"}])
      listed(store, "<pre>#{HTML.escape(django)}</pre>", status: 500, type: "text/html").should eq([{LOW, "Django: is_staff/email/id/password"}])
      listed(store, message(%(The option "x" does not exist. Defined options are: "limit", "sort".))).should eq([{LOW, "Symfony: limit/sort"}])
    end
  end

  it "flags the values of an enum, Low when one is a right" do
    with_store do |store|
      {"role must be one of the following values: user, admin"               => "class-validator or yup: admin/user",
       "Invalid enum value. Expected 'user' | 'admin', received 'x'"         => "Zod: admin/user",
       %(Invalid option: expected one of "user"|"admin")                     => "Zod: admin/user",
       %("role" must be one of [user, admin])                                => "Joi: admin/user",
       "Input should be 'user', 'admin' or 'guest'"                          => "Pydantic: admin/user/guest",
       "value is not a valid enumeration member; permitted: 'user', 'admin'" => "Pydantic: admin/user",
       "not one of the values accepted for Enum class: [USER, ADMIN]"        => "Jackson enum: ADMIN/USER"}.each do |text, evidence|
        listed(store, message(text)).should eq([{LOW, evidence}]), text
      end
      listed(store, message("order must be one of the following values: asc, desc")).should eq([{INFO, "class-validator or yup: asc/desc"}])
      listed(store, %({"errors":[{"params":{"allowedValues":["asc","desc"]}}]})).should eq([{INFO, "ajv: asc/desc"}])
    end
  end

  it "leaves other errors, one value and good answers alone" do
    with_store do |store|
      {"Input should be a valid integer", "role must be a string", "type must be one of the following values: user", "x must not be one of the following values: a, b",
       "Unknown properties: a, b", "The operation is permitted: yes and no", "level must be one of the following values: 1, 2, 3"}.each { |text| listed(store, message(text)).should be_empty, text }
      listed(store, message("role must be one of the following values: user, admin"), status: 200).should be_empty
    end
  end

  it "stays quick on a body made of openings" do
    with_store do |store|
      started = Time.instant
      {"known properties: ", "into field. Choices are: a, ", %("allowedValues":[), "be one of the following values: &", "Input should be 'a"}.each do |piece|
        listed(store, piece * (64_000 // piece.size))
      end
      (Time.instant - started).should be < 1.second
    end
  end

  it "knows Joi without quotes and express-openapi-validator" do
    with_store do |store|
      {"role must be one of [admin, user]" => 1, %("role" must be one of [admin, user]) => 1,
       "request.body.role should be equal to one of the allowed values: admin, user" => 1, "page must be one of [10, 20]" => 0}.each do |message, count|
        probe_analyze(store, resp_head: "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n\r\n", status: 400, content_type: "application/json",
          body: {message: message}.to_json).count(&.code.==("error_lists_fields")).should eq(count), message
      end
    end
  end

  it "names no framework for a list without quotes, and leaves out one about a header" do
    with_store do |store|
      {"gender must be one of [MALE, FEMALE]" => ["validator: MALE/FEMALE"], %("gender" must be one of [MALE, FEMALE]) => ["Joi: MALE/FEMALE"], "Content-Type must be one of [application/json, text/plain]" => [] of String,
       "Origin must be one of [https://a.acme.test, https://b.acme.test]" => [] of String, "Sorry, but gender must be one of [MALE, FEMALE]" => [] of String}.each do |message, evidence|
        probe_analyze(store, resp_head: "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n\r\n", status: 400, content_type: "application/json", body: {message: message}.to_json)
          .select(&.code.==("error_lists_fields")).map(&.evidence).should eq(evidence), message
      end
    end
  end
end
