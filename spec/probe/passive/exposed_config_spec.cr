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

  it "reads a .env that a script sends as a page, and not the example a repository ships" do
    with_store do |store|
      env = "APP_NAME=Acme\nAPP_ENV=production\nDB_USERNAME=acme\nDB_PASSWORD=MKFl8zE8Ajlb0c\n"
      config_files(store, env, "text/html").should eq([".env file"])
      config_files(store, "<html>#{env}</html>", "text/html").should be_empty
      config_files(store, "APP_NAME=Acme\nDB_PASSWORD=MKFl8zE8Ajlb0c\nis what we set.\n", "text/html").should be_empty
      # The name of a user is none of its secrets.
      config_files(store, "APP_KEY=\nDB_USERNAME=root\nDB_PASSWORD=\n").should be_empty
      found = ->(target : String, body : String) do
        probe_check(Gori::Probe::Passive::ExposedConfig.new,
          probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, content_type: "text/plain", body: body)).size
      end
      found.call("/.env.example", "DB_HOST=db\nDB_PASSWORD=secret\n").should eq(0)
      found.call("/.env", "DB_HOST=db\nDB_PASSWORD=secret\n").should eq(1)
      found.call("/.env.example", env).should eq(1)
      found.call("/.env", "DB_HOST=db\nDB_USERNAME=root\nDB_PASSWORD=\n").should eq(1)
      found.call("/.env", "DB_HOST=db\nSITE_PASS=hunter\n").should eq(1)
      found.call("/.env", "DB_HOST=db\nDB_PORT=5432\n").should eq(0)
      found.call("/.env.example", "DB_HOST=db\nDB_USERNAME=root\n").should eq(0)
      found.call("/conf", "DB_USERNAME=root\nDB_PASS=\"my own pw\"\n").should eq(1)
      # An installer's language file, and a guide.
      found.call("/lang/en.txt", "DB_USER=Database user\nDB_PASS=Database password\n").should eq(0)
      found.call("/setup.txt", "DB_USER=wordpress\nDB_PASS=yourpassword\n").should eq(0)
      found.call("/setup.txt", "DB_USER=wordpress\nDB_PASS=YourKeyboard77\n").should eq(1)
      {"/download?file=.env", "/download?file=..%2F..%2F.env&dl=1", "/.env~", "/.env_backup", "/config/prod.env"}
        .each { |path| found.call(path, "DB_HOST=db\nDB_USERNAME=root\n").should eq(1), path }
      found.call("/docs/environment", "DB_HOST=db\nDB_USERNAME=root\n").should eq(0)
    end
  end

  it "reads the other formats a password file has" do
    with_store do |store|
      {"root:$y$j9T$F5Jx5fExrKuPp53xLKQ..1$X3DX6M94c7o.9agCG9G317fhZg9SqC.5i5rd.RhAtQ7", "bob:{SHA}W6ph5Mm5Pz8GgiULbPgzG37mj9g=", "bob:$1$saltsalt$qjXMvbEw8oaL.CzflDtaK/"}
        .each { |line| config_files(store, "#{line}\n").should eq([".htpasswd credentials"]), line }
      config_files(store, "dn: uid=bob\nuserPassword: {SHA}W6ph5Mm5Pz8GgiULbPgzG37mj9g=\n").should be_empty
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

  # A line that was a comment and a record at once doubled the ways to read the file.
  it "reads a password file behind many comments that look like records" do
    with_store do |store|
      comments = "# owner:ops width:12px\n" * 60
      config_files(store, "#{comments}admin:$apr1$abcd1234$0123456789abcdefghijkl\n").should eq([".htpasswd credentials"])
      Time.measure { config_files(store, "#{comments * 5}a{b:c}\n").should be_empty }.should be < 1.second
    end
  end

  it "reads a wp-config.php that is PHP and has a password, not one quoted or a sample" do
    with_store do |store|
      line = "define( 'DB_PASSWORD', 'hunter2' );"
      config_files(store, "<?php\n#{line}\n").should eq(["wp-config.php credentials"])
      config_files(store, "<?php\ndefine( 'DB_PASSWORD', 'password_here' );\n").should be_empty
      # A JSON file API, whose writer escapes the bracket.
      config_files(store, %({"content":"\\u003c?php\\n#{line}"}), "application/json").should eq(["wp-config.php credentials"])
      config_files(store, "<?\n#{line}\n").should eq(["wp-config.php credentials"])
      config_files(store, "# WordPress\n\n```php\n#{line}\n```\n").should be_empty
      config_files(store, %([{"content":{"rendered":"<pre>#{line}</pre>"}}]), "application/json").should be_empty
    end
  end

  it "counts a password in a URL, a _PWD and a key in either quotes in a body that answered /.env" do
    pem = "-----BEGIN PRIVATE KEY-----\nMIIEvQIB\n-----END PRIVATE KEY-----"
    ["APP=shop\nREDIS_URL=redis://:p4ss@cache:6379/0\n", "APP=shop\nMONGO_URL=mongodb://root:hunter2@db/x\n", "APP=shop\nDB_PWD=hunter2\n",
     "APP=shop\nJWT_PRIVATE_KEY='#{pem}'\n", "APP=shop\nJWT_PRIVATE_KEY=\"#{pem}\"\n"].each do |body|
      {body, Gori::Probe::Passive::ExposedConfig.dotenv_lines?(body)}.should eq({body, true})
    end
    ["APP=shop\nREDIS_URL=redis://cache:6379/0\n", "APP=shop\nDB_PWD=\n", "APP=shop\nHOME=https://acme.test/a:b@c\n",
     "APP='shop\nis open\n"].each do |body|
      {body, Gori::Probe::Passive::ExposedConfig.dotenv_lines?(body)}.should eq({body, false})
    end
  end

  it "names the server files a wordlist or a directory index turns up" do
    with_store do |store|
      tail = PROBE_KEY_TAIL
      {
        "-- MySQL dump 10.13  Distrib 8.0.36, for Linux (x86_64)\n--\n-- Host: db\n"                   => "SQL dump",
        "/*M!999999\\- enable the sandbox mode */ \n-- MariaDB dump 10.19\n"                           => "SQL dump",
        "--\n-- PostgreSQL database dump\n--\n"                                                        => "SQL dump",
        "-- phpMyAdmin SQL Dump\n-- version 5.2.1\n"                                                   => "SQL dump",
        "SQLite format 3\0\u0010\0\u0001\u0001\0@  "                                                   => "SQLite database",
        %({\n  "version": 4,\n  "terraform_version": "1.7.0",\n  "serial": 3})                         => "Terraform state",
        "apiVersion: v1\nkind: Config\nusers:\n- name: a\n  user:\n    token: #{tail}\n"               => "kubeconfig",
        "[default]\naws_access_key_id = #{PROBE_AWS_KEY_ID}\naws_secret_access_key = #{tail}abcd\n"    => "AWS credentials file",
        "registry=https://npm.acme.test/\n//npm.acme.test/:_authToken=#{tail}\n"                       => ".npmrc credentials",
        %({"auths":{"registry.acme.test":{"auth":"#{tail}"}}})                                         => "Docker registry credentials",
        "machine git.acme.test login ci password #{tail}\n"                                            => ".netrc credentials",
        "ref: refs/heads/main\n"                                                                       => ".git/HEAD",
        "DIRC\0\0\0\u0002\0\0\0\u0001"                                                                 => ".git/index",
        "[2026-12-01 10:00:00] production.ERROR: SQLSTATE[HY000] {\"exception\":1}\n"                  => "Laravel or Symfony log",
        "[01-Dec-2026 10:00:00 UTC] PHP Warning:  Undefined variable $a in /var/www/x.php on line 3\n" => "PHP error log",
        "I, [2026-12-01T10:00:00.123456 #42]  INFO -- : Started GET \"/\"\n"                           => "Rails log",
        %(203.0.113.9 - - [01/Dec/2026:10:00:00 +0000] "GET / HTTP/1.1" 200 1 "-" "x"\n) * 2           => "web server access log",
        "2026/12/01 10:00:00 [error] 42#42: *1 open() \"/x\" failed\n"                                 => "web server error log",
      }.each do |body, label|
        config_files(store, body, "application/octet-stream").should eq([label]), label
      end
    end
  end

  it "leaves templates, manifests and other text that share a word with one" do
    with_store do |store|
      {"-- a query I wrote\nSELECT 1;\n",
       "apiVersion: v1\nkind: Config\nusers:\n- name: a\n  user:\n    exec:\n      command: aws\n",
       "apiVersion: v1\nkind: ConfigMap\ndata:\n  password: abcdefgh1\n",
       "[default]\naws_secret_access_key = wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY\n",
       "//registry.npmjs.org/:_authToken=${NPM_TOKEN}\n",
       %({"auths":{"registry.acme.test":{}}}),
       "machine example login me password <password>\n",
       "ref: refs/heads/main is where HEAD points\n",
       %({"version":4,"name":"x"}),
       "[2026-12-01] release notes\n",
      }.each { |body| config_files(store, body).should be_empty, body }
    end
  end

  it "leaves a file a user stored: a download, a sandboxed view, a code host" do
    with_store do |store|
      body = "-- MySQL dump 10.13\n"
      {"Content-Disposition: attachment; filename=x.sql\r\n", "Content-Security-Policy: default-src 'none'; sandbox\r\n"}.each do |header|
        probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n#{header}\r\n", content_type: "text/plain", body: body))
          .should_not contain("exposed_config")
      end
      probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", content_type: "text/plain", body: body,
        host: "raw.githubusercontent.com")).should_not contain("exposed_config")
    end
  end

  it "takes a kubeconfig from its first key only, not a page that quotes one" do
    with_store do |store|
      snippet = "apiVersion: v1\nkind: Config\nusers:\n- name: a\n  user:\n    password: some-password\n"
      config_files(store, "# Clusters\n\nWrite this:\n\n#{snippet}", "text/markdown").should be_empty
      config_files(store, snippet.sub("some-password", "<your-password-here>")).should be_empty
      config_files(store, "---\n# generated\n#{snippet}").should eq(["kubeconfig"])
      config_files(store, "clusters:\n- name: a\nkind: Config\nusers:\n- user:\n    token: #{PROBE_KEY_TAIL}\n").should eq(["kubeconfig"])
    end
  end

  it "reads the banner of the other dump tools" do
    with_store do |store|
      heidi = "-- --------------------------------------------------------\n-- Host:   127.0.0.1\n-- Server version:   8.0.30\n-- Server OS:  Win64\n-- HeidiSQL Version:  12.1.0.6537\n"
      config_files(store, heidi).should eq(["SQL dump"])
      config_files(store, "-- Adminer 4.8.1 MySQL 8.0.30 dump\n\nSET NAMES utf8;\n").should eq(["SQL dump"])
    end
  end

  it "leaves a file whose secret was taken out, and another tool's kind: Config" do
    with_store do |store|
      {"REDACTED", "DATA+OMITTED"}.each do |value|
        config_files(store, "apiVersion: v1\nkind: Config\nusers:\n- user:\n    client-key-data: #{value}\n").should be_empty, value
      end
      config_files(store, "apiVersion: skaffold/v4beta6\nkind: Config\ndeploy:\n  password: localdevonly\n").should be_empty
      config_files(store, "[default]\naws_secret_access_key = #{"X" * 40}\n").should be_empty
      {"$NPM_TOKEN", "npm_#{"x" * 36}"}.each do |value|
        config_files(store, "//registry.npmjs.org/:_authToken=#{value}\n").should be_empty, value
      end
    end
  end

  it "leaves a file of variables that a build ships to the page" do
    with_store do |store|
      config_files(store, "VITE_API_URL=https://api.acme.test\nVITE_RECAPTCHA_SITE_KEY=6LcWxoF48AXwBxofBcNBdxwN8DxN\n").should be_empty
      config_files(store, "VITE_API_URL=https://api.acme.test\nRECAPTCHA_PRIVATE_KEY=6LcWxoF48AXwBxofBcNBdxwN8DxN\n").should eq([".env file"])
    end
  end

  it "wants a password in a wp-config, and no file of a repository or a guide" do
    with_store do |store|
      found = ->(body : String, target : String, host : String, type : String) { probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", content_type: type, body: body, target: target, host: host).count(&.code.==("exposed_config")) }
      config = ->(value : String) { "<?php\ndefine('DB_NAME','wp');\ndefine('DB_PASSWORD', #{value});\n" }
      { %('S3cretpw!') => 1, %("S3cretpw!") => 1, "getenv('DB_PASSWORD')" => 0, "$_ENV['DB_PASSWORD']" => 0, "''" => 0, "'password_here'" => 0 }.each do |value, count|
        found.call(config.call(value), "/wp-config.php.bak", "acme.test", "text/plain").should eq(count), value
      end
      found.call(config.call("'S3cretpw!'"), "/a/b/main/wp-config.php", "raw.githubusercontent.com", "text/plain").should eq(0)
      env = "APP_ENV=production\nDB_HOST=db\nDB_USERNAME=root\nDB_PASSWORD=Hunt3rTwoo\n"
      found.call(env, "/.env", "acme.test", "text/plain").should eq(1)
      found.call(env, "/a/b/main/.env", "raw.githubusercontent.com", "text/plain").should eq(0)
      found.call("# Setup\n\n#{env}", "/docs/setup.md", "acme.test", "text/markdown").should eq(0)
      {"PHP Strict Standards:  x", "PHP Recoverable fatal error:  x", "WordPress database error Table x", "Cron unschedule event error for hook: x", "PHP Warning:  x"}.each do |line|
        found.call("[30-Dec-2026 10:00:00 UTC] #{line}\n", "/wp-content/debug.log", "acme.test", "text/plain").should eq(1), line
      end
    end
  end

  it "finds the password wp-config.php falls back to, and the keys that sign its cookies" do
    with_store do |store|
      found = ->(lines : String) { probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n", content_type: "text/plain", target: "/wp-config.php.bak", body: "<?php\n#{lines}\n").count(&.code.==("exposed_config")) }
      key = "k8!fj2)sdK3#lqp0Zx7vN1mR5tY9uW4e"
      {"define('DB_PASSWORD', getenv('DB_PASSWORD') ?: 's3cr3tPw');" => 1, "define('DB_PASSWORD', $_ENV['DB_PW'] ?? 's3cr3tPw');" => 1, "define('DB_PASSWORD', base64_decode('czNjcjN0'));" => 1,
       %q(define('DB_PASSWORD', '"abc12');) => 1, %q(define('DB_PASSWORD', '\'abc12');) => 1, "define('DB_PASSWORD', '');\ndefine('AUTH_KEY', '#{key}');" => 1, "define('DB_PASSWORD', $pw);\ndefine( 'SECURE_AUTH_KEY',  '#{key}' );" => 1,
       "define('DB_PASSWORD', getenv('X') ?: 'password_here');" => 0, "define( 'DB_PASSWORD', 'password_here' );\ndefine( 'AUTH_KEY',         'put your unique phrase here' );" => 0,
       "define( 'DB_PASSWORD', getenv_docker('WORDPRESS_DB_PASSWORD', 'example password') );\ndefine( 'AUTH_KEY', getenv_docker('WORDPRESS_AUTH_KEY', 'put your unique phrase here') );" => 0}
        .each { |lines, count| found.call(lines).should eq(count), lines }
      # In JSON a line break is two characters, so the next setting is on the same line.
      {"'password_here'" => 0, %("password_here") => 0, %("") => 0, "'s3cr3tPw'" => 1, %("s3cr3tPw") => 1}.each do |value, count|
        sample = {content: "<?php\ndefine( 'DB_PASSWORD', #{value} );\ndefine( 'AUTH_KEY', 'a8f$kd02..x' );\n$table_prefix = 'wp_';\n"}.to_json
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", content_type: "application/json", target: "/api/file", body: sample).count(&.code.==("exposed_config")).should eq(count), value
      end
    end
  end

  it "reads the settings of a Spring or a Rails application when they hold a password" do
    with_store do |store|
      spring = ->(password : String) { "# prod\nserver:\n  port: 8080\nspring:\n  datasource:\n    username: shop\n    password: #{password}\n" }
      rails = "production:\n  adapter: postgresql\n  username: shop\n  password: \"#{PROBE_KEY_TAIL[0, 10]}\"\n"
      {spring.call(PROBE_KEY_TAIL[0, 10]), rails}.each { |body| config_files(store, body, "application/x-yaml").should eq(["Spring or Rails settings with a password"]), body }
      {"${DB_PASSWORD}", "password", "ENC(#{PROBE_KEY_TAIL})", "changeme1", "password1", "changeit123", "'{cipher}682bc5a9f0e1'", "vault:v1:8SDd3WHDOjf7",
       "vault:secret/data/db#pass1", "arn:aws:secretsmanager:eu-west-1:1:secret:db1", "*db_pass1", "'@db.password1@'", "'%DB_PASS1%'", "__DB_PASS1__"}.each { |value| config_files(store, spring.call(value)).should be_empty, value }
      config_files(store, "title: Rails\nbody: |\n  #{rails.gsub("\n", "\n  ")}\n").should be_empty # an article
      config_files(store, "ko:\n  adapter: 어댑터\n  password: 비밀번호8자이상\n").should be_empty
    end
  end
end
