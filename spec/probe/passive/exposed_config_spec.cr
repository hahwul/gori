require "../../spec_helper"
require "../../support/probe_harness"

private def config_files(store, body : String, ct : String? = "text/plain") : Array(String?)
  probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", content_type: ct, body: body)
    .select(&.code.==("exposed_config")).map(&.evidence)
end

describe Gori::Probe::Passive::ExposedConfig do
  it "reads a .env by its shape when no key of it is a well-known one" do
    with_store do |store|
      {"NODE_ENV=production\nPORT=3000\nTWILIO_AUTH_TOKEN=0123456789abcdef\n",
       "; app\n[main]\nHOST=db\nADMIN_PASS=\"S3cretValue\"\n",
       "server.port=8080\nspring.datasource.password=S3cretValue\n"}.each do |body|
        config_files(store, body, "application/octet-stream").should eq([".env file"]), body
      end
    end
  end

  it "does not take a language file, a template or an example for one" do
    with_store do |store|
      {"COM_LOGIN=\"Log in\"\nCOM_LOGIN_PASSWORD=\"Password\"\nCOM_RESET_PASSWORD=\"Reset it in 2 steps\"\n",
       "#!/bin/sh\nDB_PASSWORD=$(cat /run/secrets/db)\n",
       "DB_HOST={{ host }}\nDB_PASSWORD={{ pass }}\n",
       "APP_KEY=\nDB_PASSWORD=changeme\nJWT_SECRET=your-secret-here\n",
       "A=1\nAPI_KEY=your_api_key_123\n",
       "Set these:\nA=1\nGITHUB_TOKEN=x9x9x9x9x9\n",
       "A=1\nGITHUB_TOKEN=x9x9x9x9x9\nand restart\n"}.each do |body|
        config_files(store, body).should be_empty, body
      end
      # A real value beside a placeholder is still one.
      config_files(store, "DB_PASSWORD=changeme\nJWT_SECRET=k3Jf82hhs\n").should eq([".env file"])
    end
  end

  it "reads a git config or a password file that is the body, not one quoted in it" do
    with_store do |store|
      git = "[core]\n\trepositoryformatversion = 0\n"
      config_files(store, git).should eq([".git/config"])
      config_files(store, "# managed\n[user]\n\tname = x\n#{git}").should eq([".git/config"])
      config_files(store, "# Attack\n\nServe this:\n\n#{git}").should be_empty
      record = "admin:$apr1$H6uskkkW$IgXLP6ewTrSuBkTrqE8wj/\n"
      config_files(store, record).should eq([".htpasswd credentials"])
      config_files(store, "# users\ndaemon:*:18375:0:99999:7:::\n\n#{record}").should eq([".htpasswd credentials"])
      config_files(store, "Add this line:\n#{record}").should be_empty
    end
  end

  it "reads the actuator's older /env, and /configprops" do
    with_store do |store|
      config_files(store, %({"profiles":["prod"],"server.ports":{"local.server.port":8080},"systemProperties":{}}), "application/json")
        .should eq(["Spring actuator env"])
      config_files(store, %({"contexts":{"application":{"beans":{"spring.datasource-o.s.X":{"prefix":"spring.datasource","properties":{"url":"x"}}}}}}), "application/json")
        .should eq(["Spring actuator configprops"])
      config_files(store, %({"prefix":"a","properties":{"url":"x"}}), "application/json").should be_empty
    end
  end

  it "keeps a password that only starts like a placeholder" do
    with_store do |store|
      {"my_Str0ng_pw!9", "my-secret-pw", "<b0gus!pw", "xxx9Kd!s2"}.each do |value|
        config_files(store, "DB_HOST=db\nDB_PASSWORD=#{value}\n").should eq([".env file"]), value
      end
      {"<your password>", "<password>", "xxxxxxxx", "xxxx-xxxx", "change_me"}.each do |value|
        config_files(store, "DB_HOST=db\nDB_PASSWORD=#{value}\n").should be_empty, value
      end
    end
  end

  it "reads an .htpasswd behind records of other kinds" do
    with_store do |store|
      record = "alice:$apr1$abcdefgh$0123456789abcdefghijkl\n"
      {"bob:{SHA}0DPiKuNIrrVmD8IUCuw1hQxNqZc=:Bob Smith\n", "John Doe:$apr1$abcdefgh$0123456789abcdefghijkl\n", "# staff\n\n"}.each do |lead|
        config_files(store, lead + record).should eq([".htpasswd credentials"]), lead
      end
      {"Note: a record looks so\n", "services:\n  web:\n", "- one:two\n"}.each do |lead|
        config_files(store, lead + record).should be_empty, lead
      end
    end
  end
end
