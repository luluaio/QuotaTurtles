#!/usr/bin/env bash
# Prepare the local QuotaTurtles signing identity. Runtime authorization is managed by macOS.
set -euo pipefail
umask 077

CERT_NAME="QuotaTurtles Local Dev"
KEYCHAIN="${QUOTATURTLES_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
CERT_DIR="$HOME/Library/Application Support/QuotaTurtles"
LOCAL_CERT="$CERT_DIR/local-signing-cert.pem"

REQUESTED_FINGERPRINT=""
case "${1:-}" in
  ""|--identity)
    if [[ $# -gt 1 ]]; then
      echo "用法: $0 [--identity | --trust-existing SHA1]" >&2
      exit 1
    fi
    ;;
  --trust-existing)
    if [[ $# -ne 2 || ! "$2" =~ ^[[:xdigit:]]{40}$ ]]; then
      echo "请提供已确认的 QuotaTurtles 签名证书 SHA-1 指纹（40 位十六进制）。" >&2
      exit 1
    fi
    REQUESTED_FINGERPRINT="$(printf '%s' "$2" | tr '[:lower:]' '[:upper:]')"
    ;;
  *)
    echo "用法: $0 [--identity | --trust-existing SHA1]" >&2
    exit 1
    ;;
esac

find_local_identities() {
  security find-identity "$@" -p codesigning "$KEYCHAIN" |
    awk -v valid_only="${1:-}" '
      $2 ~ /^[[:xdigit:]]+$/ && length($2) == 40 && $0 ~ /"QuotaTurtles Local Dev"([[:space:]]|$)/ {
        if (!valid_only || $0 ~ /"QuotaTurtles Local Dev"[[:space:]]*$/) print toupper($2)
      }' |
    sort -u
}

report_identity() {
  echo "固定签名证书已就绪: $CERT_NAME" >&2
  if [[ "${1:-}" == "--identity" ]]; then
    printf '%s\n' "$FINGERPRINT"
  fi
}

cert_fingerprint() {
  /usr/bin/openssl x509 -in "$1" -noout -sha1 -fingerprint | tr -d ':' | cut -d= -f2
}

prepare_temp() {
  TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/quotaturtles-signing.XXXXXX")"
  trap 'rm -rf "$TMP_DIR"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

pin_certificate() {
  mkdir -p "$CERT_DIR"
  if ! cp -n "$1" "$LOCAL_CERT" ||
    [[ "$(cert_fingerprint "$LOCAL_CERT")" != "$FINGERPRINT" ]]; then
    echo "已有另一个 QuotaTurtles 签名设置，请重新运行。" >&2
    exit 1
  fi
}

VALID_IDENTITIES="$(find_local_identities -v)"
if [[ -f "$LOCAL_CERT" ]]; then
  FINGERPRINT="$(cert_fingerprint "$LOCAL_CERT")"
  if [[ ! "$FINGERPRINT" =~ ^[[:xdigit:]]{40}$ ]]; then
    echo "无法读取 QuotaTurtles 的本地签名证书。" >&2
    exit 1
  fi
  if [[ -n "$REQUESTED_FINGERPRINT" && "$REQUESTED_FINGERPRINT" != "$FINGERPRINT" ]]; then
    echo "指定的证书与记录的 QuotaTurtles 签名证书不一致。" >&2
    exit 1
  fi
  if grep -Fxq "$FINGERPRINT" <<< "$VALID_IDENTITIES"; then
    report_identity "$@"
    exit 0
  fi
  ALL_IDENTITIES="$(find_local_identities)"
  if ! grep -Fxq "$FINGERPRINT" <<< "$ALL_IDENTITIES"; then
    echo "钥匙串中找不到原 QuotaTurtles 签名身份。请找回原证书及私钥，或显式指定其他可信签名身份。" >&2
    exit 1
  fi
elif [[ -n "$REQUESTED_FINGERPRINT" ]]; then
  FINGERPRINT="$REQUESTED_FINGERPRINT"
  ALL_IDENTITIES="$(find_local_identities)"
  if ! grep -Fxq "$FINGERPRINT" <<< "$ALL_IDENTITIES"; then
    echo "找不到与该指纹匹配的 QuotaTurtles 证书和私钥。" >&2
    exit 1
  fi

  prepare_temp
  security find-certificate -a -c "$CERT_NAME" -p "$KEYCHAIN" |
    awk -v dir="$TMP_DIR" '
      /^-----BEGIN CERTIFICATE-----$/ { output = dir "/candidate-" ++count ".pem" }
      output { print > output }
      /^-----END CERTIFICATE-----$/ { close(output); output = "" }'
  for candidate in "$TMP_DIR"/candidate-*.pem; do
    if [[ -f "$candidate" && "$(cert_fingerprint "$candidate")" == "$FINGERPRINT" ]]; then
      pin_certificate "$candidate"
      break
    fi
  done
  if [[ ! -f "$LOCAL_CERT" ]]; then
    echo "无法从指定钥匙串读取匹配的 QuotaTurtles 公共证书。" >&2
    exit 1
  fi
elif [[ -n "$VALID_IDENTITIES" ]]; then
  if [[ "$VALID_IDENTITIES" == *$'\n'* ]]; then
    echo "有多个同名签名身份，请通过 QUOTATURTLES_SIGN_IDENTITY 指定证书指纹。" >&2
    exit 1
  fi
  FINGERPRINT="$VALID_IDENTITIES"
  report_identity "$@"
  exit 0
else
  # A matching name is insufficient proof that we generated an existing certificate.
  if security find-certificate -c "$CERT_NAME" "$KEYCHAIN" >/dev/null 2>&1; then
    echo "钥匙串中已有同名证书。请核对证书后运行 $0 --trust-existing SHA1。" >&2
    exit 1
  fi

  prepare_temp

  cat > "$TMP_DIR/cert.cnf" <<'EOF'
[req]
distinguished_name = req_dn
x509_extensions = v3_codesign
prompt = no

[req_dn]
CN = QuotaTurtles Local Dev
O = QuotaTurtles Local Build

[v3_codesign]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
EOF

  echo "正在生成 QuotaTurtles 本地代码签名证书…" >&2
  /usr/bin/openssl genrsa -out "$TMP_DIR/identity.pem" 2048
  /usr/bin/openssl req -new -x509 -sha256 -days 3650 \
    -key "$TMP_DIR/identity.pem" -out "$TMP_DIR/cert.pem" -config "$TMP_DIR/cert.cnf"
  FINGERPRINT="$(cert_fingerprint "$TMP_DIR/cert.pem")"
  cat "$TMP_DIR/cert.pem" >> "$TMP_DIR/identity.pem"

  # Keep only the public certificate so a canceled trust prompt can safely be retried.
  pin_certificate "$TMP_DIR/cert.pem"
  if ! security import "$TMP_DIR/identity.pem" -k "$KEYCHAIN" -f pemseq -t agg \
    -x -T /usr/bin/codesign >/dev/null; then
    rm -f "$LOCAL_CERT"
    exit 1
  fi
  rm -f "$TMP_DIR/identity.pem"
fi

if ! grep -Fxq "$FINGERPRINT" <<< "$VALID_IDENTITIES"; then
  echo "请在 macOS 的授权对话框中确认信任 QuotaTurtles 本地证书，仅用于代码签名。" >&2
  security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$LOCAL_CERT" >/dev/null
  VALID_IDENTITIES="$(find_local_identities -v)"
fi
if ! grep -Fxq "$FINGERPRINT" <<< "$VALID_IDENTITIES"; then
  echo "QuotaTurtles 签名身份尚未生效，请检查钥匙串中的代码签名信任设置。" >&2
  exit 1
fi
report_identity "$@"
