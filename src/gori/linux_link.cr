# Crystal passes -rdynamic by default. With a large enough Linux binary the
# loader can then fail before main with "undefined symbol: environ" and a
# Crystal method name as the version. This affects both gori and the spec
# runner. Neither needs to export its symbols to dynamically loaded code.
# Attach the flag to a used lib so Crystal emits it, and only opt in from
# the two executable entry points.
{% if flag?(:linux) %}
  @[Link(ldflags: "-Wl,--no-export-dynamic")]
  lib LibC
  end
{% end %}
