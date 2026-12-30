require "../../spec_helper"
require "../../support/probe_harness"

private LOW    = Gori::Store::Severity::Low
private MEDIUM = Gori::Store::Severity::Medium

private def filters(store, target = "/api/users", *, body : String? = nil, type = "application/json", status = 200)
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n\r\n", status: status,
    content_type: "application/json", body: "[]", target: target, method: body ? "POST" : "GET", req_body: body,
    req_headers: body ? "Content-Type: #{type}\r\n" : "")
  probe_check(Gori::Probe::Passive::OrmFilterParam.new, detail).map { |d| {d.severity, d.evidence} }
end

describe Gori::Probe::Passive::OrmFilterParam do
  it "leaves dates of a column whose name ends like a text's, and a description of filters alone" do
    with_store do |store|
      {"q[hotel_start]=2026-01-01", "q[last_login_start]=2026-01-01", "filter[secret_question][gte]=1", "filter[password_option][gte]=1"}.each do |query|
        filters(store, "/x?#{query}").should be_empty, query
      end
      [%({"filters":{"name":{"contains":true,"type":"text","label":"Name"}}}), %({"query":"GetUsers","extensions":{},"where":{"name":{"contains":"a"}}})].each do |body|
        filters(store, body: body).should be_empty, body
      end
    end
  end

  it "does not take what describes a secret for the secret" do
    with_store do |store|
      {"filter[credential_description][contains]=aws", "filter[apiKeyDescription][contains]=ci"}.each do |query|
        filters(store, "/api/keys?#{query}").map(&.[0]).should eq([LOW]), query
      end
      {"api_key_usage__gt=0", "api_token_version__gte=3", "filter[secret_version][gte]=3", "filter[credential_region][gte]=3", "filter[secret_location][gte]=3"}.each do |query|
        filters(store, "/api/keys?#{query}").should be_empty, query
      end
    end
  end

  it "keeps Ransack's own predicates, and texts that begin with digits" do
    with_store do |store|
      {"q[encrypted_password_does_not_match]=abc" => MEDIUM, "q[email_does_not_match_any][]=a" => LOW, "q[phone_start]=010" => LOW, "q[username_end]=99" => LOW,
       "credentials_json__contains=key" => MEDIUM, "secret_message__contains=a" => MEDIUM}.each do |query, severity|
        filters(store, "/api/users?#{query}").map(&.[0]).should eq([severity]), query
      end
      {"q[best_match]=a", "q[price_start]=100", "q[contract_start]=2026", "password_last_set__lt=2026-01-01", "pwdLastSet[gte]=1", "password_updated__gte=1",
       "passwordModified[gte]=1", "api_key_last_used__gte=1", "password_reset_requested__gte=1", "password_age__gt=90"}.each do |query|
        filters(store, "/api/users?#{query}").should be_empty, query
      end
    end
  end

  it "reads a filter beside a search text, an option of the API, or a value out of range" do
    with_store do |store|
      [%({"query":"shoes","filters":{"password":{"$contains":"a"}}}), %({"query":"","where":{"password":{"startsWith":"a"}}}),
       %({"where":{"password":{"startsWith":"a","ignoreCase":true}}}), %({"where":{"password":{"startsWith":"a"},"id":{"gt":18446744073709551615}}}),
       %({"where":{"password":{"startsWith":"a"}},"note":"cut \\ud83d"})].each do |body|
        filters(store, body: body).map(&.[0]).should eq([MEDIUM]), body
      end
      [%({"query":"{ users(where: {password: {startsWith: \\"a\\"}}) { id } }","where":{"password":{"startsWith":"a"}}}),
       %({"query":{"more_like_this":{"fields":["title"],"like":"once"}}}), %({"password":{"contains":"a digit","message":"Add a digit"}})].each do |body|
        filters(store, body: body).should be_empty, body
      end
    end
  end

  it "reads the operators that only one framework has, on a secret column" do
    with_store do |store|
      {"where[password][greater_than]=a", "where[password][less_than_equal]=a", "filters[password][$eqi]=a", "filters[password][$notContainsi]=a",
       "filter[password][_nempty]=true", "filter[password][_nistarts_with]=a", "filter[password][_nnull]=true"}.each do |query|
        filters(store, "/api/users?#{query}").should eq([{MEDIUM, query.partition('=')[0]}]), query
      end
      [[%({"resetPasswordToken":{"$exists":true}}), "resetPasswordToken.$exists"], [%({"where":{"password":{"_between":["a","b"]}}}), "where.password._between"],
       [%({"where":{"password":{"exists":true}}}), "where.password.exists"], [%({"resetToken":{"not":"E"}}), "resetToken.not"]].each do |(body, name)|
        filters(store, body: body).should eq([{MEDIUM, name}]), body
      end
    end
  end

  it "does not lose a secret column among others, nor the end of a long name" do
    with_store do |store|
      others = {"email", "name", "phone"}.map { |c| %({"#{c}":{"contains":"a"}}) }.join(',')
      filters(store, body: %({"where":{"OR":[#{others},{"password":{"startsWith":"a"}}]}})).should eq([{MEDIUM, "where.OR.password.startsWith"}])
      filters(store, "/?a__contains=1&b__contains=1&c__contains=1&where=#{URI.encode_www_form(%({"password":{"startsWith":"a"}}))}").should eq([{MEDIUM, "where.password.startsWith"}])
      filters(store, "/?filters[$and][0][createdBy][memberships][users][resetPasswordToken][$startsWith]=a").should eq([{MEDIUM, "…[memberships][users][resetPasswordToken][$startsWith]"}])
    end
  end

  it "reads the names of Django and Ransack as JSON keys" do
    with_store do |store|
      filters(store, body: %({"username__startswith":"a","password__startswith":"pbkdf2"})).should eq([{MEDIUM, "password__startswith"}])
      filters(store, body: %({"filter":{"created_by__user__password__contains":"a"}})).should eq([{MEDIUM, "filter.created_by__user__password__contains"}])
      filters(store, body: %({"q":{"reset_password_token_start":"a"}})).should eq([{MEDIUM, "q.reset_password_token_start"}])
    end
  end

  it "leaves periods, columns about a secret, and JSON that is no filter alone" do
    with_store do |store|
      {"q[date_start]=2026-01-01&q[date_end]=2026-02-01", "q[price_start]=10", "q[best_match]=1", "q[front_end]=1", "nutrients[salt][lte]=0.3",
       "password_length[gte]=8", "passwordStrength[gte]=3", "password_age__gt=90", "password_attempts__gt=3"}.each { |query| filters(store, "/api/users?#{query}").should be_empty, query }
      [%({"components":{"securitySchemes":{"api_key":{"type":"apiKey","name":"X-Key","in":"header"}}}}),
       %([{"operationName":"Q","variables":{"where":{"password":{"_eq":"a"},"title":{"_ilike":"%a%"}}},"query":"query Q{a}"}]),
       %({"password":{"regex":"^.{8}$","min":8}}), %({"messages":{"password":{"equals":"Passwords must match","startsWith":"No"}}}), %({"password":{"in":"header"}}),
       %({"query":{"more_like_this":{"fields":["title"],"like":"text"}}})].each { |body| filters(store, body: body).should be_empty, body }
    end
  end

  it "flags an operator that reads part of a value, in the spelling of each framework" do
    with_store do |store|
      {"username__startswith=a"                                     => "username__startswith",
       "token__icontains=usdt"                                      => "token__icontains",
       "author__name__icontains=a"                                  => "author__name__icontains",
       "q[email_cont]=a"                                            => "q[email_cont]",
       "q%5Bemail_or_name_cont_any%5D%5B%5D=a"                      => "q[email_or_name_cont_any][]",
       "filters[email][$contains]=a"                                => "filters[email][$contains]",
       "filters%5Bauthor%5D%5Bemail%5D%5B%24startsWith%5D=a"        => "filters[author][email][$startsWith]",
       "filter[email][_starts_with]=a"                              => "filter[email][_starts_with]",
       "where[email][like]=a"                                       => "where[email][like]",
       "email[startsWith]=a"                                        => "email[startsWith]",
       "username[$regex]=%5Ea"                                      => "username[$regex]",
       "filter=%7B%22email%22%3A%7B%22_contains%22%3A%22a%22%7D%7D" => "filter.email._contains",
      }.each { |query, name| filters(store, "/api/users?page=1&#{query}").should eq([{LOW, name}]), query }
    end
  end

  it "raises a secret column to Medium, with any operator" do
    with_store do |store|
      {"password__startswith=a", "author__password__gt=a", "resetToken[not]=E", "q[reset_password_token_start]=a", "password[$ne]=x",
       "q[user_api_key_eq]=a", "filters[passwordResetToken][$eq]=a", "user__password_hash__regex=a"}.each do |query|
        filters(store, "/api/users?name__icontains=x&#{query}").should eq([{MEDIUM, query.partition('=')[0]}]), query
      end
    end
  end

  it "reads a filter out of a JSON or form body" do
    with_store do |store|
      filters(store, body: %({"where":{"AND":[{"email":{"startsWith":"a","mode":"insensitive"}}]}})).should eq([{LOW, "where.AND.email.startsWith"}])
      filters(store, body: %({"where":{"user":{"is":{"password":{"gte":"a"}}}}})).should eq([{MEDIUM, "where.user.is.password.gte"}])
      filters(store, body: %({"username":"admin","password":{"$ne":null}})).should eq([{MEDIUM, "password.$ne"}])
      filters(store, body: "a=1&name__contains=x", type: "application/x-www-form-urlencoded").should eq([{LOW, "name__contains"}])
    end
  end

  it "leaves ordinary filters, refused requests and other APIs alone" do
    with_store do |store|
      {"created_at__gte=2026-01-01", "id__in=1,2", "price[lt]=10", "created[gte]=1700000000", "reactions[like]=1", "tags[]=a", "q[s]=name+asc",
       "is_staff__exact=1", "columns[0][search][value]=a", "columns[0][search][regex]=false", "__EVENTTARGET=x", "user__password=hunter2", "filter[name]=a",
       "filter[contains]=a", "$filter=startswith(name,'a')", "variables=%7B%22where%22%3A%7B%22name%22%3A%7B%22contains%22%3A%22a%22%7D%7D%7D",
       "q[created_at_gteq]=2026-01-01", "utm__source=a", "password_changed_at__gte=2026-01-01", "filters[api_key_id][$eq]=7", "hasPassword[eq]=true&passwordless[not]=1"}.each { |query| filters(store, "/api/users?#{query}").should be_empty, query }
      filters(store, "/api/users?password__startswith=a", status: 400).should be_empty
      [%({"query":"query($w:W){users(where:$w){id}}","variables":{"w":{"where":{"password":{"_like":"a%"}}}}}), %({"contains":"a"}),
       %({"options":{"like":true}}), %({"where":{"id":{"in":[1,2]}}}), %({"query":{"range":{"price":{"gte":10}}}}), %({"rule":{"not":"x"}}),
       %({"where":{"email":), %("a")].each { |body| filters(store, body: body).should be_empty, body }
      filters(store, body: "user__password=x&user__name=y", type: "application/x-www-form-urlencoded").should be_empty
    end
  end

  it "stays quick on a request made of filters" do
    with_store do |store|
      nested = %({"where":) * 3000
      started = Time.instant
      filters(store, "/?" + "a[" * 30_000)
      filters(store, "/?" + "a__b[$contains]&" * 4000)
      filters(store, body: nested)
      filters(store, body: %({"where":{#{(0...4000).join(',') { |i| %("k#{i}":{"not":1}) }}}}))
      (Time.instant - started).should be < 2.seconds
    end
  end

  it "tells a secret from what is only called one" do
    with_store do |store|
      {"filter[passwordProtected][eq]=true", "filter[top_secret][eq]=true"}.each { |query| filters(store, "/x?#{query}").should be_empty, query }
      {"filter[secret_santa][contains]=a", "filter[credential][contains]=MD"}.each { |query| filters(store, "/x?#{query}").map(&.[0]).should_not contain(MEDIUM), query }
      filters(store, "/x?filter[secret][contains]=a").map(&.[0]).should eq([MEDIUM])
    end
  end
end
