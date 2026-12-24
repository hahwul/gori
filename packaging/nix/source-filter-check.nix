{ lib, root }:
let
  filter = import ./source-filter.nix { inherit lib root; };
  accepts = rel: type: filter (toString root + "/" + rel) type;
in
assert builtins.all (rel: accepts rel "regular") [
  "src/main.cr"
  "src/gori/env/user_agents.txt"
  "src/gori/decoder/bestfit/bestfit874.tsv"
  "docs/content/playbooks/set-up-an-engagement.md"
  "shard.yml"
  "shard.lock"
  "LICENSE"
];
assert builtins.all (rel: accepts rel "directory") [
  "src" "src/gori" "docs" "docs/content" "docs/content/playbooks"
];
assert builtins.all (rel: !(accepts rel "directory")) [
  "lib" "bin" ".git" ".quic-deps" ".crystal-cache" "eval" "spec" "bench"
  "docs/static" "docs/content/guide" "packaging"
];
assert builtins.all (rel: !(accepts rel "regular")) [
  ".git" "README.md" "flake.nix" "justfile" "home-test/project.db"
  "docs/content/guide/mcp.md" "eval/out/results.json" "result"
];
true
