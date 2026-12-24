{ lib, root }:
path: type:
let
  rel = lib.removePrefix (toString root + "/") (toString path);
in
  builtins.elem rel [ "shard.yml" "shard.lock" "LICENSE" ]
  || (type == "directory" && builtins.elem rel [ "src" "docs" "docs/content" "docs/content/playbooks" ])
  || lib.hasPrefix "src/" rel
  || lib.hasPrefix "docs/content/playbooks/" rel
