# Sourced by commands that build or link against the local HTTP/3 libraries.
# Include the path on the first build, before the directory exists.
export PKG_CONFIG_PATH="$PWD/.quic-deps/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
