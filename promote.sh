#!/bin/bash
# Promote a GitHub Release to Cloudflare R2 (production CDN)
# Usage: ./promote.sh [tag]
#   (なし)         最新のサーバー版 (x タグ)
#   desktop        最新のデスクトップアプリ (a タグ)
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

if [ "$TAG" = "desktop" ]; then
  TAG=$(gh release list --repo "$REPO" --limit 100 --json tagName,publishedAt \
    -q '[.[] | select(.tagName | test("^a[0-9]"))] | sort_by(.publishedAt) | last | .tagName // empty')
  [ -n "$TAG" ] || { echo "[ERROR] no desktop release (a*) found"; exit 1; }
  echo "Latest desktop tag: $TAG"
fi

echo "Promoting $TAG → R2"

# デスクトップアプリ (a タグ、digitalbase の desktop-release.yml) は desktop-latest/ と desktop-$TAG/ にだけ置く。
# CLI の latest.json・vite-*・スクリプトには触らない (触ると CLI の「最新」がデスクトップのバージョンにずれる)。
# -macos / -windows のタグは片方だけなので、もう片方は desktop-latest/ に前のものが残る (copy は消さない)
case "$TAG" in a*)
  DESKTOP_DIR=$(mktemp -d)
  trap "rm -rf $DESKTOP_DIR" EXIT
  # 落とした大きさを release の大きさと比べる。gh は途中で切れると途中までのファイルを残すので、
  # そのまま上げると更新の .app.tar.gz が壊れる (2026-12-02: 218MB のうち 75MB だけ R2 に上がった)
  SIZES="$(gh release view "$TAG" --repo "$REPO" --json assets -q '.assets[] | "\(.name) \(.size)"')"
  for asset in digitalbase-desktop-macos-arm64.dmg digitalbase-desktop-macos-arm64.dmg.sha256 \
               digitalbase-desktop-macos-arm64.app.tar.gz digitalbase-desktop-macos-arm64.app.tar.gz.sig \
               digitalbase-desktop-windows-x64-setup.exe digitalbase-desktop-windows-x64-setup.exe.sha256 \
               digitalbase-desktop-windows-x64-setup.exe.sig; do
    want="$(printf '%s\n' "$SIZES" | awk -v n="$asset" '$1 == n { print $2 }')"
    if [ -z "$want" ]; then echo "  - $asset (not in $TAG, skipping)"; continue; fi
    got=""
    for attempt in 1 2 3; do
      rm -f "$DESKTOP_DIR/$asset"
      gh release download "$TAG" --repo "$REPO" -p "$asset" -D "$DESKTOP_DIR" 2>/dev/null || true
      got="$(stat -f%z "$DESKTOP_DIR/$asset" 2>/dev/null || stat -c%s "$DESKTOP_DIR/$asset" 2>/dev/null || echo 0)"
      [ "$got" = "$want" ] && break
      echo "  ! $asset: got $got of $want bytes (try $attempt)"
    done
    [ "$got" = "$want" ] || { echo "[ERROR] could not download $asset completely"; exit 1; }
    echo "  ✓ $asset"
  done
  ls "$DESKTOP_DIR"/digitalbase-desktop-* >/dev/null 2>&1 || { echo "[ERROR] $TAG has no desktop assets"; exit 1; }
  (cd "$DESKTOP_DIR" && for sum in *.sha256; do shasum -a 256 -c "$sum"; done)
  # アプリのアップデート (Tauri の updater) が見る latest-<OS>-<CPU>.json。OS ごとに別のファイルにする
  # (-macos / -windows のタグは片方だけ出すので、OS ごとにバージョンが違ってよいように)。中身は desktop-$TAG/ を指す
  RAW="${TAG#a}"; RAW="${RAW%%-*}"; DAY="${RAW%%.*}"; BUILD=0
  [ "$RAW" = "$DAY" ] || BUILD="${RAW#*.}"
  VERSION="${DAY:2:2}.$((10#${DAY:4:2})).$((10#${DAY:6:2} * 10 + 10#$BUILD))"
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
  rclone copy "$DESKTOP_DIR/" "$BUCKET/desktop-latest/" --progress
  rclone copy "$DESKTOP_DIR/" "$BUCKET/desktop-$TAG/" --progress
  echo "Done."
  echo "Public URL: https://pub-a2cab4360f1748cab5ae1c0f12cddc0a.r2.dev/desktop-latest/"
  exit 0
  ;;
esac

TMPDIR=$(mktemp -d)
trap "rm -rf $TMPDIR" EXIT

echo "Downloading release assets..."
for asset in "${ASSETS[@]}"; do
  gh release download "$TAG" --repo "$REPO" -p "$asset" -D "$TMPDIR" 2>/dev/null \
    && echo "  ✓ $asset" \
    || echo "  - $asset (not found, skipping)"
done

# deb/rpm は release の Linux 本体からここで作る (CI の runner は使わない。nfpm か Docker が要る)
PKG_DIR="${DB_PKG_DIR:-$(cd "$(dirname "$0")/../digitalbase/pkg" 2>/dev/null && pwd || true)}"
echo "Building deb/rpm..."
if [ -n "$PKG_DIR" ] && [ -x "$PKG_DIR/build-packages.sh" ]; then
  "$PKG_DIR/build-packages.sh" "$TMPDIR" "$TAG" || echo "  - deb/rpm (failed, skipping)"
else
  echo "  - deb/rpm (digitalbase/pkg not found; set DB_PKG_DIR, skipping)"
fi

# pgvector (Windows) zip は本線 release (x*) とは独立した固定タグ release
# 'pgvector-latest' に置かれる (release-pgvector-windows.yml が rolling 上書き)。
# 固定タグを直接参照するので、x* の本数・latest に一切依存しない。版非依存の固定名
# pgvector-pg<major>-windows-x64.zip をバイナリと同じく R2 (vite-latest / vite-$TAG) に同梱。
PGVEC_TAG="pgvector-latest"
echo "Downloading pgvector (Windows) assets from $PGVEC_TAG release..."
gh release download "$PGVEC_TAG" --repo "$REPO" -p "pgvector-pg*-windows-x64.zip*" -D "$TMPDIR" 2>/dev/null \
  && echo "  ✓ pgvector ($PGVEC_TAG)" \
  || echo "  - pgvector assets (not found in $PGVEC_TAG, skipping)"

# latest.json: app 内の「最新状況を確認」と installer が参照するバージョン (タグ x20261012.4 → "26.10.124"、
# 年.月.(日×10 + その日の枝番)。digitalbase の api/scripts/release_version.sh と同じ規則)。
# 推論エンジンのバージョンは各機械で決める (installer の --vllm-version / 管理画面の「バージョンを変更」、無ければ latest)
RAW="${TAG#x}"; RAW="${RAW%%-*}"; DAY="${RAW%%.*}"; BUILD=0
[ "$RAW" = "$DAY" ] || BUILD="${RAW#*.}"
VERSION="${DAY:2:2}.$((10#${DAY:4:2})).$((10#${DAY:6:2} * 10 + 10#$BUILD))"
printf '{"version":"%s","released_at":"%s"}\n' "$VERSION" "$(date -u +%Y-%m-%d)" > "$TMPDIR/latest.json"
echo "  ✓ latest.json (version $VERSION)"

echo "Uploading to R2..."
rclone copy "$TMPDIR/" "$BUCKET/vite-latest/" --progress
rclone copy "$TMPDIR/" "$BUCKET/vite-$TAG/" --progress
rclone copy "$TMPDIR/" "$BUCKET/vite-$VERSION/" --progress

echo "Uploading scripts to R2..."
SCRIPT_DIR="$(cd "$(dirname "$0")/scripts" && pwd)"
rclone copy "$SCRIPT_DIR/" "$BUCKET/vite-scripts/" --progress \
  --header-upload "Content-Type: text/plain; charset=utf-8"

# echo "Uploading README.md to R2..."
# ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
# rclone copyto "$ROOT_DIR/README.md" "$BUCKET/vite-README.md" --s3-no-check-bucket

echo "Done."
echo "Public URL: https://pub-a2cab4360f1748cab5ae1c0f12cddc0a.r2.dev/vite-latest/"
