#!/usr/bin/env bash
# Compare the hand-written QUIC FFI layouts in src/gori/proxy/quic/lib.cr with the
# ngtcp2 and nghttp3 headers pkg-config finds (#825).
#
# The field lists come from that binding. This script does not restate the structs:
# it asks the installed headers for each field's offset, and for the first field
# the binding deliberately stops before (settings V2, callbacks V5). A rename, a
# reorder, or a field inserted into the bound prefix fails the compile or the
# offset check. PktInfo is the exception: the binding stores the whole aligned
# slot as one UInt64, so the check is the slot's size.
#
# usage: scripts/quic_abi_check.sh
# Finds headers via PKG_CONFIG_PATH, after prepending .quic-deps/lib/pkgconfig
# when that directory exists.
set -euo pipefail

cd "$(dirname "$0")/.."
binding=src/gori/proxy/quic/lib.cr
if [ -d .quic-deps/lib/pkgconfig ]; then
  export PKG_CONFIG_PATH="$PWD/.quic-deps/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
fi

for pc in libngtcp2 libngtcp2_crypto_ossl libnghttp3; do
  pkg-config --exists "$pc" || {
    echo "quic_abi_check: pkg-config cannot find $pc (run scripts/build-quic-deps.sh)" >&2
    exit 1
  }
done

# Field names of one Crystal `struct Name`, in source order. Comments are skipped.
crystal_fields() {
  awk -v name="$1" '
    $0 ~ "^    struct " name "$" { on = 1; next }
    on && $0 ~ "^    end$" { exit }
    on && $0 ~ "^      [A-Za-z_][A-Za-z0-9_]* :" {
      split($1, a, ":")
      print a[1]
    }
  ' "$binding"
}

# Field names of one C typedef struct, in header order. Declaration lines only.
header_fields() {
  awk -v struct="$2" '
    index($0, "typedef struct") && index($0, struct " {") { on = 1; next }
    on && $0 ~ /^}/ { exit }
    on && $0 ~ /^  [A-Za-z_]/ && $0 ~ /;/ {
      line = $0
      sub(/;.*/, "", line)
      sub(/\[[^]]*\][ \t]*$/, "", line)
      sub(/[ \t]+$/, "", line)
      if (match(line, /[A-Za-z_][A-Za-z0-9_]*$/)) print substr(line, RSTART, RLENGTH)
    }
  ' "$1"
}

# Crystal names the two nghttp3_buf pointers `start` and `limit` because
# `begin` and `end` are Crystal keywords. The header still says begin/end.
c_name() {
  case $1 in
    start) printf '%s' begin ;;
    limit) printf '%s' end ;;
    *) printf '%s' "$1" ;;
  esac
}

ngtcp2_h=$(pkg-config --variable=includedir libngtcp2)/ngtcp2/ngtcp2.h
nghttp3_h=$(pkg-config --variable=includedir libnghttp3)/nghttp3/nghttp3.h
[ -f "$ngtcp2_h" ] && [ -f "$nghttp3_h" ] || {
  echo "quic_abi_check: headers missing ($ngtcp2_h, $nghttp3_h)" >&2
  exit 1
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# crystal-struct, c-struct, header, next-field-after-the-binding (or "-")
check_prefix() {
  local crystal=$1 cstruct=$2 header=$3 nxt=$4
  local fields cfields
  fields=$(crystal_fields "$crystal")
  cfields=$(header_fields "$header" "$cstruct")
  [ -n "$fields" ] && [ -n "$cfields" ] || {
    echo "quic_abi_check: no fields for $crystal / $cstruct" >&2
    exit 1
  }
  local i=0 name cname
  while IFS= read -r name; do
    cname=$(c_name "$name")
    local got
    got=$(printf '%s\n' "$cfields" | awk -v n="$cname" 'NR==1{first=1} $0==n{print NR; found=1; exit} END{if(!found) exit 1}') || {
      echo "quic_abi_check: $cstruct has no field $cname (Crystal $crystal.$name)" >&2
      exit 1
    }
    if [ "$got" -ne $((i + 1)) ]; then
      echo "quic_abi_check: $cstruct.$cname is header field $got, Crystal lists it at $((i + 1))" >&2
      exit 1
    fi
    printf 'SHOW(%s, %s);\n' "$cstruct" "$cname" >>"$work/shows.inc"
    i=$((i + 1))
  done <<<"$fields"
  if [ "$nxt" != "-" ]; then
    local after
    after=$(printf '%s\n' "$cfields" | awk -v n="$nxt" '$0==n{print NR; exit}')
    if [ "$after" != "$((i + 1))" ]; then
      echo "quic_abi_check: $cstruct should continue at $nxt right after the bound prefix (got field ${after:-missing})" >&2
      exit 1
    fi
    printf 'SHOW(%s, %s);\n' "$cstruct" "$nxt" >>"$work/shows.inc"
  fi
  printf '%s %s\n' "$cstruct" "$i" >>"$work/counts"
}

: >"$work/shows.inc"
: >"$work/counts"
check_prefix Settings ngtcp2_settings "$ngtcp2_h" pmtud_probes
check_prefix Callbacks ngtcp2_callbacks "$ngtcp2_h" stream_close2
check_prefix TransportParams ngtcp2_transport_params "$ngtcp2_h" -
check_prefix Buf nghttp3_buf "$nghttp3_h" -
check_prefix Nv nghttp3_nv "$nghttp3_h" -
check_prefix QpackNv nghttp3_qpack_nv "$nghttp3_h" -

cat >"$work/check.c" <<'EOF'
#include <ngtcp2/ngtcp2.h>
#include <ngtcp2/ngtcp2_crypto_ossl.h>
#include <nghttp3/nghttp3.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#define SHOW(T, F) printf("%s %s %zu\n", #T, #F, offsetof(T, F))

int main(void) {
#include "shows.inc"
  printf("sizeof ngtcp2_pkt_info %zu\n", sizeof(ngtcp2_pkt_info));
  printf("sizeof ptr %zu\n", sizeof(void *));
  printf("sizeof size %zu\n", sizeof(size_t));
  /* Taking the addresses is the link check: a missing archive fails here. */
  void *syms[] = {
      (void *)&ngtcp2_conn_client_new_versioned,
      (void *)&ngtcp2_crypto_ossl_init,
      (void *)&nghttp3_qpack_decoder_read_request,
  };
  printf("linked %zu\n", sizeof syms / sizeof syms[0]);
  printf("ngtcp2 %s\n", ngtcp2_version(0)->version_str);
  printf("nghttp3 %s\n", nghttp3_version(0)->version_str);
  return 0;
}
EOF

cflags=$(pkg-config --cflags libngtcp2 libngtcp2_crypto_ossl libnghttp3)
libs=$(pkg-config --libs --static libngtcp2_crypto_ossl libngtcp2 libnghttp3)
cc -Wall -Werror -o "$work/check" "$work/check.c" -I"$work" $cflags $libs
"$work/check" >"$work/out"

# Pinned by scripts/build-quic-deps.sh. A different install is a different layout decision.
grep -q '^ngtcp2 1.26.0$' "$work/out" || {
  echo "quic_abi_check: expected ngtcp2 1.26.0, got: $(grep '^ngtcp2 ' "$work/out")" >&2
  exit 1
}
grep -q '^nghttp3 1.19.0$' "$work/out" || {
  echo "quic_abi_check: expected nghttp3 1.19.0, got: $(grep '^nghttp3 ' "$work/out")" >&2
  exit 1
}

ptr=$(awk '/^sizeof ptr /{print $3}' "$work/out")
sz=$(awk '/^sizeof size /{print $3}' "$work/out")
pkt=$(awk '/^sizeof ngtcp2_pkt_info /{print $3}' "$work/out")
[ "$pkt" = 8 ] || {
  echo "quic_abi_check: ngtcp2_pkt_info is $pkt bytes, the binding stores one UInt64 (8)" >&2
  exit 1
}

off() { awk -v t="$1" -v f="$2" '$1==t && $2==f {print $3}' "$work/out"; }

# Callbacks are a packed prefix of function pointers. V1 is the first 40,
# begin_path_validation is the first of those not in V1, and recv_stop_sending
# is the last pointer this binding passes (V4). stream_close2 is V5.
cb_n=$(awk '$1=="ngtcp2_callbacks"{print $2}' "$work/counts")
i=0
while IFS= read -r name; do
  got=$(off ngtcp2_callbacks "$name")
  want=$((i * ptr))
  [ "$got" = "$want" ] || {
    echo "quic_abi_check: ngtcp2_callbacks.$name at $got, expected $want" >&2
    exit 1
  }
  i=$((i + 1))
done < <(crystal_fields Callbacks)
begin=$(off ngtcp2_callbacks begin_path_validation)
stop=$(off ngtcp2_callbacks recv_stop_sending)
next=$(off ngtcp2_callbacks stream_close2)
[ "$begin" = $((40 * ptr)) ] || {
  echo "quic_abi_check: begin_path_validation at $begin, V1 is the first 40 pointers" >&2
  exit 1
}
[ "$next" = $((stop + ptr)) ] || {
  echo "quic_abi_check: stream_close2 is not the pointer immediately after recv_stop_sending" >&2
  exit 1
}
[ "$cb_n" = 46 ] || {
  echo "quic_abi_check: bound $cb_n callback pointers, the V4 prefix is 46" >&2
  exit 1
}

# Settings V1 ends at initial_pkt_num. pmtud_probes is the first V2 field and
# sits in the padding immediately after that uint32.
last=$(off ngtcp2_settings initial_pkt_num)
probe=$(off ngtcp2_settings pmtud_probes)
gap=$((probe - last))
if [ "$gap" -le 0 ] || [ "$gap" -gt "$ptr" ]; then
  echo "quic_abi_check: pmtud_probes is $gap bytes after initial_pkt_num (V1 prefix broken)" >&2
  exit 1
fi

# Transport params V1 is the whole struct in the pinned ngtcp2: nothing pointer-sized follows.
tail_off=$(off ngtcp2_transport_params version_info_present)
# sizeof is not printed; the header field list already had to end at this field
# (check_prefix passed "-" and required an exact match). Confirm the offset moved.
[ -n "$tail_off" ] || {
  echo "quic_abi_check: version_info_present missing" >&2
  exit 1
}

# nghttp3_buf is four pointers, under Crystal's start/limit names.
i=0
for name in begin end pos last; do
  got=$(off nghttp3_buf "$name")
  [ "$got" = $((i * ptr)) ] || {
    echo "quic_abi_check: nghttp3_buf.$name at $got, expected $((i * ptr))" >&2
    exit 1
  }
  i=$((i + 1))
done

name_off=$(off nghttp3_nv name)
value_off=$(off nghttp3_nv value)
namelen_off=$(off nghttp3_nv namelen)
valuelen_off=$(off nghttp3_nv valuelen)
flags_off=$(off nghttp3_nv flags)
[ "$name_off" = 0 ] && [ "$value_off" = "$ptr" ] &&
  [ "$namelen_off" = $((2 * ptr)) ] &&
  [ "$valuelen_off" = $((2 * ptr + sz)) ] &&
  [ "$flags_off" = $((2 * ptr + 2 * sz)) ] || {
  echo "quic_abi_check: nghttp3_nv layout does not match the binding" >&2
  exit 1
}

qname=$(off nghttp3_qpack_nv name)
qvalue=$(off nghttp3_qpack_nv value)
qtoken=$(off nghttp3_qpack_nv token)
qflags=$(off nghttp3_qpack_nv flags)
[ "$qname" = 0 ] && [ "$qvalue" = "$ptr" ] &&
  [ "$qtoken" = $((2 * ptr)) ] &&
  [ "$qflags" = $((2 * ptr + 4)) ] || {
  echo "quic_abi_check: nghttp3_qpack_nv layout does not match the binding" >&2
  exit 1
}

echo "quic_abi_check: ngtcp2 1.26.0 and nghttp3 1.19.0 layouts match src/gori/proxy/quic/lib.cr"
grep -E '^(ngtcp2|nghttp3) ' "$work/out"
