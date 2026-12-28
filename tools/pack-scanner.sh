#!/usr/bin/env bash
# ==================================================================
#  Pack REM Scanner for the routers: build → gzip → encrypt with the
#  INSTALLATION PASSWORD → update manifest.txt. Run it yourself (the
#  password never leaves this computer), then commit and push.
#
#     bash tools/pack-scanner.sh                     # source found automatically
#     bash tools/pack-scanner.sh --src ../SkyNet-BOT/scanner
#     PACK_VER=2.7.6 bash tools/pack-scanner.sh --bin rem-scanner-linux-arm64   # ready binary, no Go
#
#  Needs: openssl, gzip, sha256sum (all in Git Bash on Windows), and Go
#  when building from source. Checks that the password is the same one
#  the VPN-manager installer uses, so routers need only one password.
# ==================================================================
set -euo pipefail

ARCH=aarch64; GOARCH=arm64
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="rem-scanner-$ARCH.enc"
SRC=""; BIN=""
while [ $# -gt 0 ]; do
  case "$1" in
    --src) SRC="$2"; shift 2;;
    --bin) BIN="$2"; shift 2;;
    -h|--help) sed -n '2,15p' "$0"; exit 0;;
    *) echo "unknown argument: $1" >&2; exit 2;;
  esac
done

die(){ echo "[ERR ] $*" >&2; exit 1; }
for c in openssl gzip sha256sum awk; do command -v "$c" >/dev/null || die "$c not found"; done
openssl enc -help 2>&1 | grep -q pbkdf2 || die "openssl is too old (no -pbkdf2); use OpenSSL 1.1.1+ (Git Bash has it)"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# ---- 1. scanner binary ------------------------------------------
VER=""
if [ -n "$BIN" ]; then
  [ -f "$BIN" ] || die "no such file: $BIN"
  cp "$BIN" "$WORK/rem-scanner"
else
  if [ -z "$SRC" ]; then
    for d in "${SKYNET_BOT:-}/scanner" "$ROOT/../SkyNet-BOT/scanner" "$ROOT/../skynet-bot/scanner" \
             "$HOME/Downloads/Claude/SkyNet-BOT/scanner" "${USERPROFILE:-/nonexistent}/Downloads/Claude/SkyNet-BOT/scanner"; do
      [ -f "$d/main.go" ] && { SRC="$d"; break; }
    done
  fi
  [ -n "$SRC" ] && [ -f "$SRC/main.go" ] || die "SkyNet-BOT/scanner not found: pass --src DIR or --bin FILE"
  command -v go >/dev/null || die "Go not found (or use --bin with a ready rem-scanner-linux-arm64)"
  VER="$(sed -n 's/^const version = "\(.*\)"/\1/p' "$SRC/main.go")"
  echo "[ .. ] building REM Scanner $VER for linux/$GOARCH from $SRC…"
  ( cd "$SRC" && CGO_ENABLED=0 GOOS=linux GOARCH=$GOARCH go build -trimpath -ldflags "-s -w" -o "$WORK/rem-scanner" . )
fi
# must be a Linux ARM64 executable (ELF, e_machine 0xB7)
[ "$(head -c 4 "$WORK/rem-scanner" | od -An -tx1 | tr -d ' \n')" = 7f454c46 ] || die "not a Linux executable"
[ "$(od -An -tx1 -j18 -N2 "$WORK/rem-scanner" | tr -d ' \n')" = b700 ] || die "not an ARM64 (aarch64) build"
[ -n "$VER" ] || VER="${PACK_VER:-unknown}"
echo "[ OK ] scanner $VER: $(( $(wc -c <"$WORK/rem-scanner") / 1048576 )) MB"

# ---- 2. password ----------------------------------------------------
read -r -s -p "Installation password: " P1; echo
read -r -s -p "Repeat the password: " P2; echo
[ -n "$P1" ] || die "empty password"
[ "$P1" = "$P2" ] || die "passwords differ"
export PULSE_PACK_PASS="$P1"; unset P1 P2

# the same password as the VPN-manager installer? (decrypt it and compare with its sha in the manifest)
PROW="$(awk -v a="$ARCH" '$1==a{print; exit}' "$ROOT/manifest.txt" 2>/dev/null || true)"
if [ -n "$PROW" ]; then
  PENC="$(echo "$PROW" | awk '{print $2}')"; PSHA="$(echo "$PROW" | awk '{print $3}')"
  if [ -f "$ROOT/$PENC" ]; then
    got="$(openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass env:PULSE_PACK_PASS -in "$ROOT/$PENC" 2>/dev/null | sha256sum | awk '{print $1}' || true)"
    [ "$got" = "$PSHA" ] || die "this is NOT the installation password of $PENC — routers would need two passwords. Nothing changed."
    echo "[ OK ] password matches the VPN-manager installer"
  fi
fi

# ---- 3. gzip + encrypt + self-check -------------------------------
gzip -9n -c "$WORK/rem-scanner" >"$WORK/rem-scanner.gz"
SHA="$(sha256sum "$WORK/rem-scanner.gz" | awk '{print $1}')"
openssl enc -aes-256-cbc -salt -pbkdf2 -iter 200000 -pass env:PULSE_PACK_PASS -in "$WORK/rem-scanner.gz" -out "$WORK/$OUT"
got="$(openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass env:PULSE_PACK_PASS -in "$WORK/$OUT" | sha256sum | awk '{print $1}' || true)"
[ "$got" = "$SHA" ] || die "self-check failed"
unset PULSE_PACK_PASS
mv "$WORK/$OUT" "$ROOT/$OUT"

# ---- 4. manifest: replace or add the scanner row --------------------
touch "$ROOT/manifest.txt"
awk -v a="scanner-$ARCH" '$1!=a' "$ROOT/manifest.txt" >"$WORK/manifest"
printf 'scanner-%s\t%s\t%s\t%s\n' "$ARCH" "$OUT" "$SHA" "$VER" >>"$WORK/manifest"
cp "$WORK/manifest" "$ROOT/manifest.txt"

echo "[ OK ] $OUT ($(( $(wc -c <"$ROOT/$OUT") / 1048576 )) MB) and manifest.txt updated:"
cat "$ROOT/manifest.txt"
echo
echo "Now publish:"
echo "  git add $OUT manifest.txt && git commit -m \"REM Scanner $VER for routers\" && git push"
