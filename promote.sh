#!/bin/bash
# Promote a GitHub Release to Cloudflare R2 (production CDN)
# Usage: ./promote.sh [tag]
#   (なし)         最新のサーバー版 (x タグ)
#   desktop        最新のデスクトップアプリ (a タグ)
#   docker [x タグ] Docker のイメージ。最新のサーバー版 (か、そのタグ) の Linux の実行ファイルから作って Docker Hub に上げる
#   pkg [x タグ]    deb と rpm。最新のサーバー版 (か、そのタグ) の Linux の実行ファイルから作って R2 に上げる
#   x20261217 など  そのタグ
set -e

REPO="lmlight-app/dist_vite"
BUCKET="r2:lmlightbinary"
TAG="${1:-latest}"

ASSETS=(
  # Ollama edition
  "lmlight-vite-linux-amd64"
  "lmlight-vite-linux-amd64.sha256"
  "lmlight-vite-linux-arm64"
  "lmlight-vite-linux-arm64.sha256"
  "lmlight-vite-macos-arm64"
  "lmlight-vite-macos-arm64.sha256"
  "lmlight-vite-windows-amd64.exe"
  "lmlight-vite-windows-amd64.exe.sha256"
#   "ai-server-installer-windows.exe"
#   "ai-server-installer-windows.exe.sha256"
  # vLLM edition — 統一binary化により廃止 (install-linux-vllm.sh は lmlight-vite-linux-* + LLM_BACKEND=vllm を使用)
  # "lmlight-vite-vllm-linux-amd64"
  # "lmlight-vite-vllm-linux-amd64.sha256"
  # "lmlight-vite-vllm-linux-arm64"
  # "lmlight-vite-vllm-linux-arm64.sha256"
)

# Resolve actual tag name if "latest"
if [ "$TAG" = "latest" ]; then
  TAG=$(gh release view --repo "$REPO" --json tagName -q .tagName)
  echo "Latest tag: $TAG"
fi

# docker と pkg の対象。指定が無ければ最新の x タグ (-linux などの試しは選ばない)
server_tag() {
  TAG="$1"
  if [ -z "$TAG" ]; then
    TAG=$(gh release list --repo "$REPO" --limit 100 --json tagName,publishedAt \
      -q '[.[] | select(.tagName | test("^x[0-9]+(\\.[0-9]+)?$"))] | sort_by(.publishedAt) | last | .tagName // empty')
    [ -n "$TAG" ] || { echo "[ERROR] no server release (x*) found"; exit 1; }
    echo "Latest server tag: $TAG"
  fi
}

# タグ x20261012.4 → "26.10.124" (年.月.(日×10 + その日の枝番))。digitalbase の api/scripts/release_version.sh と同じ規則
version_of() {
  local raw="${1#[xa]}" day build=0
  raw="${raw%%-*}"; day="${raw%%.*}"
  [ "$raw" = "$day" ] || build="${raw#*.}"
  echo "${day:2:2}.$((10#${day:4:2})).$((10#${day:6:2} * 10 + 10#$build))"
}

# Docker のイメージは release の Linux 本体からここで作る (deb/rpm と同じ。CI の runner は使わない。この機の Docker と
# Docker Hub へのログインが要る)。イメージの作り方は digitalbase の api/Dockerfile と scripts/build-docker.sh
if [ "$TAG" = "docker" ]; then
  server_tag "${2:-}"
  NAMES="$(gh release view "$TAG" --repo "$REPO" --json assets -q '.assets[].name')"
  for asset in lmlight-vite-linux-amd64 lmlight-vite-linux-arm64; do
    printf '%s\n' "$NAMES" | grep -qx "$asset" || { echo "[ERROR] $TAG has no $asset"; exit 1; }
  done
  DOCKER_BUILD="${DB_DOCKER_BUILD:-$(cd "$(dirname "$0")/../digitalbase/scripts" 2>/dev/null && pwd || true)/build-docker.sh}"
  [ -f "$DOCKER_BUILD" ] || { echo "[ERROR] digitalbase/scripts/build-docker.sh not found; set DB_DOCKER_BUILD"; exit 1; }
  echo "Promoting $TAG → Docker Hub"
  bash "$DOCKER_BUILD" "$TAG"
  echo "Done."
  exit 0
fi

if [ "$TAG" = "desktop" ]; then
  TAG=$(gh release list --repo "$REPO" --limit 100 --json tagName,publishedAt \
    -q '[.[] | select(.tagName | test("^a[0-9]"))] | sort_by(.publishedAt) | last | .tagName // empty')
  [ -n "$TAG" ] || { echo "[ERROR] no desktop release (a*) found"; exit 1; }
  echo "Latest desktop tag: $TAG"
fi

release_sizes() {
  gh release view "$1" --repo "$REPO" --json assets -q '.assets[] | "\(.name) \(.size)"'
}

# 落とした大きさを release の大きさ ($SIZES) と比べる。gh は途中で切れると途中までのファイルを残すので、
# そのまま上げると壊れた物がお客様に届く (2026-12-02 デスクトップ、2026-12-17 Windows のサーバー版)
fetch() {
  local tag="$1" asset="$2" dir="$3" want got attempt
  want="$(printf '%s\n' "$SIZES" | awk -v n="$asset" '$1 == n { print $2 }')"
  if [ -z "$want" ]; then echo "  - $asset (not in $tag, skipping)"; return 0; fi
  for attempt in 1 2 3; do
    rm -f "$dir/$asset"
    gh release download "$tag" --repo "$REPO" -p "$asset" -D "$dir" 2>/dev/null || true
    got="$(stat -f%z "$dir/$asset" 2>/dev/null || stat -c%s "$dir/$asset" 2>/dev/null || echo 0)"
    if [ "$got" = "$want" ]; then echo "  ✓ $asset"; return 0; fi
    echo "  ! $asset: got $got of $want bytes (try $attempt)"
  done
  echo "[ERROR] could not download $asset completely. Nothing was uploaded"
  exit 1
}

# この機から上げるのは最初の 1 か所だけ。残りは R2 の中でコピーする
upload() {
  local dir="$1" first="$2" dest; shift 2
  rclone copy "$dir/" "$BUCKET/$first/" --progress
  for dest in "$@"; do rclone copy "$BUCKET/$first/" "$BUCKET/$dest/" --files-from <(ls "$dir") --progress; done
}

# deb/rpm は release の Linux 本体からここで作る (CI の runner は使わない。nfpm か Docker が要る)。
# 本体とは別に打つ。latest.json とスクリプトには触らない。1 つでも作れなければ何も上げない
if [ "$TAG" = "pkg" ]; then
  server_tag "${2:-}"
  PKG_BUILD="${DB_PKG_DIR:-$(cd "$(dirname "$0")/../digitalbase/pkg" 2>/dev/null && pwd || true)}/build-packages.sh"
  [ -f "$PKG_BUILD" ] || { echo "[ERROR] digitalbase/pkg/build-packages.sh not found; set DB_PKG_DIR"; exit 1; }
  BIN_DIR=$(mktemp -d); OUT_DIR=$(mktemp -d)
  trap 'rm -rf "$BIN_DIR" "$OUT_DIR"' EXIT
  echo "Promoting $TAG (deb/rpm) → R2"
  SIZES="$(release_sizes "$TAG")"
  for arch in amd64 arm64; do
    for asset in "lmlight-vite-linux-$arch" "lmlight-vite-linux-$arch.sha256"; do
      fetch "$TAG" "$asset" "$BIN_DIR"
      [ -f "$BIN_DIR/$asset" ] || { echo "[ERROR] $TAG has no $asset"; exit 1; }
    done
  done
  (cd "$BIN_DIR" && shasum -a 256 -c ./*.sha256)
  echo "Building deb/rpm..."
  bash "$PKG_BUILD" "$BIN_DIR" "$TAG" "$OUT_DIR"
  for package in digitalbase-{amd64,arm64}.{deb,rpm}; do
    [ -s "$OUT_DIR/$package" ] && [ -s "$OUT_DIR/$package.sha256" ] || { echo "[ERROR] $package was not built. Nothing was uploaded"; exit 1; }
  done
  upload "$OUT_DIR" "vite-$TAG" "vite-$(version_of "$TAG")" vite-latest
  echo "Done."
  exit 0
fi

echo "Promoting $TAG → R2"

# デスクトップアプリ (a タグ、digitalbase の desktop-release.yml) は desktop-latest/ と desktop-$TAG/ にだけ置く。
# CLI の latest.json・vite-*・スクリプトには触らない (触ると CLI の「最新」がデスクトップのバージョンにずれる)。
# -macos / -windows のタグは片方だけなので、もう片方は desktop-latest/ に前のものが残る (copy は消さない)
case "$TAG" in a*)
  DESKTOP_DIR=$(mktemp -d)
  trap "rm -rf $DESKTOP_DIR" EXIT
  SIZES="$(release_sizes "$TAG")"
  for asset in digitalbase-desktop-macos-arm64.dmg digitalbase-desktop-macos-arm64.dmg.sha256 \
               digitalbase-desktop-macos-arm64.app.tar.gz digitalbase-desktop-macos-arm64.app.tar.gz.sig \
               digitalbase-desktop-windows-x64-setup.exe digitalbase-desktop-windows-x64-setup.exe.sha256 \
               digitalbase-desktop-windows-x64-setup.exe.sig; do
    fetch "$TAG" "$asset" "$DESKTOP_DIR"
  done
  ls "$DESKTOP_DIR"/digitalbase-desktop-* >/dev/null 2>&1 || { echo "[ERROR] $TAG has no desktop assets"; exit 1; }
  (cd "$DESKTOP_DIR" && for sum in *.sha256; do shasum -a 256 -c "$sum"; done)
  # アプリのアップデート (Tauri の updater) が見る latest-<OS>-<CPU>.json。OS ごとに別のファイルにする
  # (-macos / -windows のタグは片方だけ出すので、OS ごとにバージョンが違ってよいように)。中身は desktop-$TAG/ を指す
  VERSION="$(version_of "$TAG")"
  for pair in "darwin-aarch64 digitalbase-desktop-macos-arm64.app.tar.gz" "windows-x86_64 digitalbase-desktop-windows-x64-setup.exe"; do
    set -- $pair
    [ -f "$DESKTOP_DIR/$2.sig" ] || continue
    python3 - "$1" "$VERSION" "$(cat "$DESKTOP_DIR/$2.sig")" "https://pub-a2cab4360f1748cab5ae1c0f12cddc0a.r2.dev/desktop-$TAG/$2" "$DESKTOP_DIR/latest-$1.json" <<'PY'
import json, sys, datetime
platform, version, signature, url, out = sys.argv[1:]
json.dump({"version": version, "pub_date": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
           "platforms": {platform: {"signature": signature, "url": url}}}, open(out, "w"), indent=2)
PY
    echo "  ✓ latest-$1.json (version $VERSION)"
  done
  upload "$DESKTOP_DIR" "desktop-$TAG" desktop-latest
  echo "Done."
  echo "Public URL: https://pub-a2cab4360f1748cab5ae1c0f12cddc0a.r2.dev/desktop-latest/"
  exit 0
  ;;
esac

TMPDIR=$(mktemp -d)
trap "rm -rf $TMPDIR" EXIT

echo "Downloading release assets..."
SIZES="$(release_sizes "$TAG")"
for asset in "${ASSETS[@]}"; do fetch "$TAG" "$asset" "$TMPDIR"; done
ls "$TMPDIR"/lmlight-vite-* >/dev/null 2>&1 || { echo "[ERROR] $TAG has no server assets"; exit 1; }
# Windows の .sha256 は行末が CRLF
(cd "$TMPDIR" && for sum in *.sha256; do tr -d '\r' < "$sum" | shasum -a 256 -c -; done)

# pgvector (Windows) zip は本線 release (x*) とは独立した固定タグ release
# 'pgvector-latest' に置かれる (release-pgvector-windows.yml が rolling 上書き)。
# 固定タグを直接参照するので、x* の本数・latest に一切依存しない。版非依存の固定名
# pgvector-pg<major>-windows-x64.zip をバイナリと同じく R2 (vite-latest / vite-$TAG) に同梱。
PGVEC_TAG="pgvector-latest"
echo "Downloading pgvector (Windows) assets from $PGVEC_TAG release..."
SIZES="$(release_sizes "$PGVEC_TAG")"
for asset in $(printf '%s\n' "$SIZES" | awk '$1 ~ /^pgvector-pg.*-windows-x64\.zip/ { print $1 }'); do fetch "$PGVEC_TAG" "$asset" "$TMPDIR"; done

# latest.json: app 内の「最新状況を確認」と installer が参照するバージョン。
# 推論エンジンのバージョンは各機械で決める (installer の --vllm-version / 管理画面の「バージョンを変更」、無ければ latest)
VERSION="$(version_of "$TAG")"
printf '{"version":"%s","released_at":"%s"}\n' "$VERSION" "$(date -u +%Y-%m-%d)" > "$TMPDIR/latest.json"
echo "  ✓ latest.json (version $VERSION)"

echo "Uploading to R2..."
upload "$TMPDIR" "vite-$TAG" "vite-$VERSION" vite-latest

echo "Uploading scripts to R2..."
SCRIPT_DIR="$(cd "$(dirname "$0")/scripts" && pwd)"
rclone copy "$SCRIPT_DIR/" "$BUCKET/vite-scripts/" --progress \
  --header-upload "Content-Type: text/plain; charset=utf-8"

# echo "Uploading README.md to R2..."
# ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
# rclone copyto "$ROOT_DIR/README.md" "$BUCKET/vite-README.md" --s3-no-check-bucket

echo "Done."
echo "Public URL: https://pub-a2cab4360f1748cab5ae1c0f12cddc0a.r2.dev/vite-latest/"
echo "deb/rpm are not included (vite-latest keeps the previous ones). Next: ./promote.sh pkg"
