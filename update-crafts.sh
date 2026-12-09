#!/usr/bin/env bash
#
# Materialise ./public from pinned upstream web releases, or refresh the pins.
#
#   ./update-crafts.sh --build              # build public/ from .craft-versions (CI/deploy)
#   ./update-crafts.sh                      # pin latest upstream releases, then build
#   ./update-crafts.sh --no-push            # pin + build without commit/tag/push
#   ./update-crafts.sh photocraft v0.16.0   # pin PhotoCraft, others latest
#   ./update-crafts.sh --force              # ignore caches / re-download everything
#
# The upstream repositories are https://github.com/storytold/<app>.
# No build tools are required: each release zip already contains a static site.
#
# Large binaries never enter git: only the pinned tag + checksum (.craft-versions)
# and the upstream commit (.craft-refs) are tracked; public/ is generated.

set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

app_owner() {
  case "$1" in
    solidcraft) printf '%s' "tangency-labs" ;;
    *) printf '%s' "storytold" ;;
  esac
}

CONFIG_FILE="$ROOT_DIR/crafts.txt"
PUBLIC_DIR="$ROOT_DIR/public"
VERSIONS_FILE="$ROOT_DIR/.craft-versions"
REFS_FILE="$ROOT_DIR/.craft-refs"
ASSETS_DIR="$ROOT_DIR/assets"
CACHE_DIR="${CRAFT_CACHE_DIR:-$ROOT_DIR/.craft-cache}"
MODE="update"
FORCE=false
NOPUSH=false
OLD_VERSIONS=""
if [[ -f "$VERSIONS_FILE" ]]; then
  OLD_VERSIONS="$(cat "$VERSIONS_FILE")"
fi
log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# Parse options up front: --build selects the pinned/offline mode used by all
# deploy targets; the default refreshes the pins from upstream releases.
POSITIONAL=()
for arg in "$@"; do
  case "$arg" in
    --build) MODE="build" ;;
    --update) MODE="update" ;;
    -f|--force) FORCE=true ;;
    --no-push) NOPUSH=true ;;
    -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown option: $arg (valid: --build, --update, -f/--force, --no-push)" ;;
    *) POSITIONAL+=("$arg") ;;
  esac
done
if (( ${#POSITIONAL[@]} > 2 )); then
  die "too many arguments (usage: $0 [--build|--update] [-f|--force] [--no-push] [app-slug] [tag])"
fi
PIN_APP="${POSITIONAL[0]:-}"
PIN_TAG="${POSITIONAL[1]:-}"
if [[ -n "$PIN_APP" ]]; then
  [[ "$PIN_APP" =~ ^[a-z0-9-]+$ ]] || die "invalid app slug: $PIN_APP"
  [[ "$MODE" == "build" ]] && die "an app slug can only be pinned in --update mode"
fi
if [[ -n "$PIN_TAG" ]]; then
  [[ "$PIN_TAG" =~ ^v[0-9] ]] || die "release tag must look like v0.16.0 (got: $PIN_TAG)"
fi
if $FORCE; then
  log "Force requested; ignoring caches and re-downloading"
fi

APP_COUNT_WORDS=(Zero One Two Three Four Five Six Seven Eight Nine Ten Eleven
  Twelve Thirteen Fourteen Fifteen Sixteen Seventeen Eighteen Nineteen Twenty)

# Read the pinned release metadata written by --update.
#
# .craft-versions lines look like: slug=v1.2.3 sha256=<hex|unavailable>
# .craft-refs     lines look like: slug=v1.2.3 ref=<upstream commit>
pin_line() {
  [[ -f "$VERSIONS_FILE" ]] || return 1
  grep -E "^${1}=" "$VERSIONS_FILE" 2>/dev/null | head -n 1
}

pin_tag() {
  local line
  line="$(pin_line "$1")" || return 1
  [[ -n "$line" ]] || return 1
  line="${line#*=}"
  printf '%s' "${line%% *}"
}

pin_sha() {
  local line
  line="$(pin_line "$1")" || return 1
  [[ -n "$line" ]] || return 1
  line="${line##*sha256=}"
  printf '%s' "${line%% *}"
}

pin_ref() {
  [[ -f "$REFS_FILE" ]] || return 1
  local line
  line="$(grep -E "^${1}=" "$REFS_FILE" 2>/dev/null | head -n 1)" || return 1
  [[ -n "$line" ]] || return 1
  line="${line##*ref=}"
  printf '%s' "${line%% *}"
}

# One download cache entry per release; gitignored and reused across builds.
cache_file_for() {
  printf '%s/%s-%s.zip' "$CACHE_DIR" "$1" "$2"
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    printf ''
  fi
}

for cmd in curl unzip find cp mv rm mkdir grep sed python3 patch; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ -f "$CONFIG_FILE" ]] || die "missing app list: $CONFIG_FILE"
if [[ "$MODE" == "build" ]]; then
  [[ -f "$VERSIONS_FILE" ]] || die "missing $VERSIONS_FILE; run ./update-crafts.sh --update first"
fi

# Auto-add any new apps published on getartcraft.com/apps to crafts.txt.
# Only in --update mode: --build must be hermetic and must not rewrite metadata.
if [[ "$MODE" == "update" ]] && command -v python3 >/dev/null 2>&1; then
  python3 - "$CONFIG_FILE" <<'PY'
import html, re, sys, urllib.request
config_path = sys.argv[1]

# getartcraft.com is behind Cloudflare, which rejects Python-urllib's default
# User-Agent with HTTP 403 (error code 1010). Send a normal browser UA.
USER_AGENT = ("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
              "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36")

def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=30) as r:
        return r.read().decode("utf-8", "replace")

try:
    with open(config_path) as f:
        existing = f.read()
except OSError:
    existing = ""
existing_slugs = set()
for line in existing.splitlines():
    line = line.split("#", 1)[0].strip()
    if line:
        existing_slugs.add(line.split()[0])

try:
    index_html = fetch("https://getartcraft.com/apps")
except Exception as e:
    print(f"warning: could not fetch app index: {e}", file=sys.stderr)
    sys.exit(0)

remote_slugs = sorted(set(re.findall(r'href="/apps/([a-z0-9-]+)"', index_html)))
added = False
for slug in remote_slugs:
    if slug in existing_slugs:
        continue
    try:
        page = html.unescape(fetch(f"https://getartcraft.com/apps/{slug}"))
    except Exception as e:
        print(f"warning: could not fetch app page for {slug}: {e}", file=sys.stderr)
        continue
    title_m = re.search(r"<title>([^:]+):\s*(.+?)</title>", page)
    name = title_m.group(1).strip() if title_m else slug.capitalize()
    raw_long = title_m.group(2).strip() if title_m else f"Open-source {slug}, rebuilt in pure Rust."
    raw_long = raw_long.split(" — ")[0].strip()
    long = raw_long if raw_long.endswith(".") else raw_long + "."
    meta_m = re.search(r"<p[^>]*>\s*([^<]+?)\s*·\s*(Early alpha|In development)\s*</p>", page)
    short = meta_m.group(1).strip() if meta_m else slug
    status_text = meta_m.group(2) if meta_m else "In development"
    status = "early" if status_text == "Early alpha" else "dev"
    long = long.replace('"', "'")
    short = short.replace('"', "'")
    name = name.replace('"', "'")
    with open(config_path, "a") as f:
        f.write(f'{slug} {name} "{short}" "{long}" {status}\n')
    existing_slugs.add(slug)
    added = True
    print(f"Auto-added new app to crafts.txt: {slug} ({name})")
if not added and not remote_slugs:
    pass
PY
fi

SLUGS=()
NAMES=()
DESCS=()
SHORTS=()
LONGS=()
STATUSES=()
TAGS=()
while IFS= read -r line; do
  line="${line%%#*}"
  line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [[ -z "$line" ]] && continue
  slug="${line%% *}"
  rest0="${line#* }"
  # The display name may contain spaces; it runs up to the first quoted field.
  name="${rest0%%\"*}"
  name="$(printf '%s' "$name" | sed -e 's/[[:space:]]*$//')"
  rest="${rest0#*\"}"
  tmp="${rest#\"}"
  short="${tmp%%\"*}"
  tmp="${tmp#*\"}"
  tmp="${tmp# }"
  long="$tmp"
  if [[ "$tmp" == \"* ]]; then
    tmp="${tmp#\"}"
    long="${tmp%%\"*}"
    tmp="${tmp#*\"}"
    tmp="${tmp# }"
  fi
  status="${tmp%% *}"
  [[ -z "$status" ]] && status="dev"
  SLUGS+=("$slug")
  NAMES+=("$name")
  SHORTS+=("$short")
  LONGS+=("$long")
  DESCS+=("$short")
  STATUSES+=("$status")
done < "$CONFIG_FILE"

[[ ${#SLUGS[@]} -gt 0 ]] || die "no apps found in $CONFIG_FILE"

# WEB_OK tracks which apps actually produced a web build; apps without one are
# still listed on the landing page, but rendered as disabled.
WEB_OK=()
for i in "${!SLUGS[@]}"; do
  WEB_OK[$i]=0
  TAGS[$i]=""
done

# Apps whose web build must stay disabled even when a web release exists:
# their WebAssembly app is barely more than a stub. The landing page keeps
# their card but links it to the GitHub releases page instead of a web build.
#   anicraft: no web release asset (native only)
#   craft-anything: web release exists but the wasm app is a stub
WEB_DISABLED=(anicraft craft-anything)

app_web_disabled() {
  local target="$1" d
  for d in "${WEB_DISABLED[@]}"; do
    [[ "$d" == "$target" ]] && return 0
  done
  return 1
}


app_index() {
  local target="$1" i
  for i in "${!SLUGS[@]}"; do
    if [[ "${SLUGS[$i]}" == "$target" ]]; then
      echo "$i"; return 0
    fi
  done
  return 1
}

if [[ -n "$PIN_APP" ]]; then
  app_index "$PIN_APP" >/dev/null || die "unknown app slug: $PIN_APP"
fi

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/crafts.XXXXXX")"
STAGE_PUBLIC="$TMP_ROOT/public"
STAGE_TMP="$TMP_ROOT/work"
mkdir -p "$STAGE_PUBLIC" "$STAGE_TMP" "$STAGE_PUBLIC/icons"

cleanup() { rm -rf "$TMP_ROOT"; }
trap cleanup EXIT

resolve_tag() {
  local slug="$1"
  local owner
  owner="$(app_owner "$slug")"
  local latest_url
  latest_url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' \
    "https://github.com/$owner/$slug/releases/latest")" \
    || die "could not query the latest release for $slug (check your network connection)"
  local tag="${latest_url##*/}"
  [[ "$tag" =~ ^v[0-9] ]] || die "unexpected latest-release URL for $slug: $latest_url"
  printf '%s' "$tag"
}

# Resolve the upstream commit a release tag points at (for provenance only).
resolve_ref() {
  local slug="$1" tag="$2" owner url peeled=""
  owner="$(app_owner "$slug")"
  url="https://github.com/$owner/$slug"
  command -v git >/dev/null 2>&1 || { printf 'unknown'; return 0; }
  peeled="$(git ls-remote --tags "$url" "refs/tags/$tag^{}" 2>/dev/null | awk 'NR==1{print $1}')"
  if [[ -z "$peeled" ]]; then
    peeled="$(git ls-remote --tags "$url" "refs/tags/$tag" 2>/dev/null | awk 'NR==1{print $1}')"
  fi
  printf '%s' "${peeled:-unknown}"
}

# Icons and hero images come from the ArtCraft site, not from the release zip,
# so fetch them even for apps that do not have a web build yet.  The small
# images are committed under ./assets and copied into the generated site.
fetch_app_media() {
  local slug="$1" target="$2"
  mkdir -p "$target/icons" "$target/images/apps/$slug"
  if [[ "$slug" == "solidcraft" ]]; then
    if ! curl -fsSL --retry 2 -o "$target/icons/$slug.svg" \
        "https://solidcraft.io/brand/solidcraft.svg" 2>/dev/null; then
      warn "could not download icon for $slug"
      rm -f "$target/icons/$slug.svg"
    fi
  else
    if ! curl -fsSL --retry 2 -o "$target/icons/$slug.webp" \
        "https://getartcraft.com/images/apps/$slug/icon.webp" 2>/dev/null; then
      warn "could not download icon for $slug"
      rm -f "$target/icons/$slug.webp"
    fi
  fi

  if [[ "$slug" != "solidcraft" ]]; then
    local hero_ok=false hero_name
    for hero_name in hero.webp color.webp; do
      if curl -fsSL --retry 2 -o "$target/images/apps/$slug/hero.webp" \
          "https://getartcraft.com/images/apps/$slug/$hero_name" 2>/dev/null; then
        hero_ok=true
        break
      fi
    done
    if ! $hero_ok; then
      warn "could not download hero image for $slug"
      rm -f "$target/images/apps/$slug/hero.webp"
    fi
  else
    if ! curl -fsSL --retry 2 -o "$target/images/apps/$slug/hero.jpg" \
        "https://solidcraft.io/media/enclosure-poster.jpg" 2>/dev/null; then
      warn "could not download hero image for $slug"
      rm -f "$target/images/apps/$slug/hero.jpg"
    fi
  fi
}

if [[ "$MODE" == "update" ]] && ! $FORCE && [[ -z "$PIN_APP" && -f "$VERSIONS_FILE" ]]; then
  log "Checking for new releases"
  ALL_CURRENT=true
  for i in "${!SLUGS[@]}"; do
    slug="${SLUGS[$i]}"
    tag="$(resolve_tag "$slug")"
    if ! grep -q "^${slug}=${tag} " "$VERSIONS_FILE" 2>/dev/null; then
      ALL_CURRENT=false
    fi
  done
  if $ALL_CURRENT; then
    log "Already up to date; nothing to do."
    exit 0
  fi
fi

if [[ "$MODE" == "update" ]]; then
  log "Refreshing app icons and hero images in assets/"
  for i in "${!SLUGS[@]}"; do
    fetch_app_media "${SLUGS[$i]}" "$ASSETS_DIR"
  done
fi

META_LINES=()
REF_LINES=()

for i in "${!SLUGS[@]}"; do
  slug="${SLUGS[$i]}"
  OWNER="$(app_owner "$slug")"

  # Keep stub/native-only apps out of the web build; preserve their existing
  # pins so .craft-versions/.craft-refs keep recording them unchanged.
  if app_web_disabled "$slug"; then
    log "[$slug] web build disabled; its card will link to the GitHub releases page"
    TAGS[$i]="$(pin_tag "$slug" || true)"
    if [[ "$MODE" == "update" ]]; then
      old_line="$(pin_line "$slug" || true)"
      [[ -n "$old_line" ]] && META_LINES+=("$old_line")
      old_ref="$(grep -E "^${slug}=" "$REFS_FILE" 2>/dev/null | head -n 1 || true)"
      [[ -n "$old_ref" ]] && REF_LINES+=("$old_ref")
    fi
    continue
  fi

  if [[ "$MODE" == "build" ]]; then
    if ! TAG="$(pin_tag "$slug")" || [[ -z "$TAG" ]]; then
      warn "[$slug] no pinned release in $VERSIONS_FILE; keeping its web build disabled"
      TAGS[$i]=""
      continue
    fi
    SHA="$(pin_sha "$slug" || printf 'unknown')"
    [[ -n "$SHA" ]] || SHA="unknown"
    if [[ "$SHA" == "unavailable" ]]; then
      log "[$slug] pinned $TAG has no web release; keeping it disabled"
      TAGS[$i]="$TAG"
      continue
    fi
  else
    if [[ -n "$PIN_APP" && "$slug" == "$PIN_APP" && -n "$PIN_TAG" ]]; then
      TAG="$PIN_TAG"
    else
      TAG="$(resolve_tag "$slug")"
    fi
    SHA="unknown"
  fi

  VERSION="${TAG#v}"
  ASSET="${slug}-web-${VERSION}.zip"
  BASE_URL="https://github.com/$OWNER/$slug/releases/download/$TAG"
  CACHE_ZIP="$(cache_file_for "$slug" "$TAG")"
  mkdir -p "$CACHE_DIR"
  DOWNLOADED=false

  # Reuse a previously downloaded archive when it matches the pinned checksum.
  if ! $FORCE && [[ -f "$CACHE_ZIP" ]]; then
    cached_sha="$(sha256_file "$CACHE_ZIP")"
    if [[ -z "$cached_sha" || "$SHA" == "unknown" || "$cached_sha" == "$SHA" ]]; then
      log "[$slug] Using cached $ASSET ($TAG)"
      cp "$CACHE_ZIP" "$STAGE_TMP/$ASSET"
    else
      warn "[$slug] cached $ASSET does not match the pin; downloading it again"
    fi
  fi

  if [[ ! -f "$STAGE_TMP/$ASSET" ]]; then
    log "[$slug] Downloading $ASSET ($TAG)"
    DOWNLOADED=true
    if ! curl -fL --retry 3 --retry-delay 2 --progress-bar \
        -o "$STAGE_TMP/$ASSET" "$BASE_URL/$ASSET"; then
      rm -f "$STAGE_TMP/$ASSET"
      TAGS[$i]="$TAG"
      # A missing web asset (404) means the app ships native builds only.
      # Record it as unavailable so cron does not retry on every run; when a
      # web build is published in a later release the tag changes and we retry.
      asset_status="$(curl -sSIL -o /dev/null -w '%{http_code}' --max-time 30 \
        "$BASE_URL/$ASSET" 2>/dev/null || printf '000')"
      if [[ "$asset_status" == "404" ]]; then
        if [[ "$MODE" == "build" ]]; then
          warn "[$slug] pinned web release $ASSET is gone (HTTP 404); disabling its web link"
        else
          log "[$slug] No web release asset $ASSET yet; disabling its web link"
        fi
        if [[ "$MODE" == "update" ]]; then
          META_LINES+=("$slug=$TAG sha256=unavailable")
          REF_LINES+=("$slug=$TAG ref=$(resolve_ref "$slug" "$TAG")")
        fi
      else
        if [[ "$MODE" == "build" ]]; then
          die "[$slug] download failed (HTTP $asset_status): $BASE_URL/$ASSET"
        fi
        warn "download failed for $slug (HTTP $asset_status); keeping the previous pin"
        old_line="$(pin_line "$slug" || true)"
        [[ -n "$old_line" ]] && META_LINES+=("$old_line")
      fi
      continue
    fi
  fi

  ACTUAL_SHA="$(sha256_file "$STAGE_TMP/$ASSET")"
  if [[ "$MODE" == "update" ]]; then
    SHA256="unknown"
    if curl -fsSL --retry 3 -o "$STAGE_TMP/SHA256SUMS.txt" \
        "$BASE_URL/SHA256SUMS.txt" 2>/dev/null; then
      CHECKSUM_LINE="$(grep -E "[[:space:]]${ASSET//./\\.}\$" \
        "$STAGE_TMP/SHA256SUMS.txt" | head -n 1 || true)"
      if [[ -n "$CHECKSUM_LINE" ]]; then
        EXPECTED="${CHECKSUM_LINE%% *}"
        if [[ -n "$ACTUAL_SHA" && "$EXPECTED" != "$ACTUAL_SHA" ]]; then
          die "SHA-256 verification failed for $slug $ASSET (expected $EXPECTED, got $ACTUAL_SHA)"
        fi
        SHA256="$EXPECTED"
      else
        warn "no checksum for $ASSET in SHA256SUMS.txt; using the downloaded hash for $slug"
        SHA256="$ACTUAL_SHA"
      fi
    else
      warn "SHA256SUMS.txt not available for $slug; using the downloaded hash"
      SHA256="$ACTUAL_SHA"
    fi
  else
    if [[ -n "$SHA" && "$SHA" != "unknown" && -n "$ACTUAL_SHA" && "$ACTUAL_SHA" != "$SHA" ]]; then
      die "[$slug] checksum mismatch for $ASSET: pinned $SHA, got $ACTUAL_SHA (upstream asset replaced?)"
    fi
    SHA256="$SHA"
    [[ "$SHA256" == "unknown" ]] && SHA256="$ACTUAL_SHA"
  fi

  if $DOWNLOADED; then
    cp "$STAGE_TMP/$ASSET" "$CACHE_ZIP" 2>/dev/null || true
  fi

  if [[ "$MODE" == "update" ]]; then
    META_LINES+=("$slug=$TAG sha256=$SHA256")
    REF_LINES+=("$slug=$TAG ref=$(resolve_ref "$slug" "$TAG")")
  fi
  TAGS[$i]="$TAG"

  log "[$slug] Extracting release"
  rm -rf "$STAGE_TMP/extract"
  mkdir -p "$STAGE_TMP/extract"
  unzip -q "$STAGE_TMP/$ASSET" -d "$STAGE_TMP/extract"
  SRC_DIR="$(find "$STAGE_TMP/extract" -mindepth 1 -maxdepth 1 -type d \
    -name "${slug}-web-*" -print -quit)"
  [[ -n "$SRC_DIR" ]] || die "release zip for $slug did not contain a ${slug}-web-* folder"
  [[ -f "$SRC_DIR/index.html" ]] || die "release for $slug is missing index.html"

  log "[$slug] Staging static site"
  DEST="$STAGE_PUBLIC/$slug"
  rm -rf "$DEST"
  mkdir -p "$DEST"
  cp -a "$SRC_DIR/." "$DEST/"

  # Apply per-app patches (PWA icons, manifest, index.html tweaks) so they
  # survive regeneration from upstream releases.
  PATCH_DIR="$ROOT_DIR/patches/$slug"
  if [[ -d "$PATCH_DIR" ]]; then
    for pf in "$PATCH_DIR"/*; do
      [[ -e "$pf" ]] || continue
      case "$(basename "$pf")" in
        *.patch) ;;
        *) cp -a "$pf" "$DEST/" ;;
      esac
    done
    for pf in "$PATCH_DIR"/*.patch; do
      [[ -e "$pf" ]] || continue
      if (cd "$DEST" && patch -p3 --forward --no-backup-if-mismatch < "$pf" >/dev/null 2>&1); then
        :
      else
        warn "could not apply patch $pf for $slug"
      fi
    done
  fi

  # Photocraft's app/ chunk imports snippets relative to app/, so mirror them there.
  if [[ "$slug" == "photocraft" && -d "$DEST/snippets" && -d "$DEST/app" ]]; then
    rm -rf "$DEST/app/snippets"
    cp -a "$DEST/snippets" "$DEST/app/snippets"
  fi

  # Fix missing commas in upstream PWA manifests (type -> purpose).
  if [[ -f "$DEST/manifest.json" ]]; then
    python3 - "$DEST/manifest.json" <<'PY2'
import re, sys
p = sys.argv[1]
s = open(p).read()
s = re.sub(r'("type": "image/png")\n(\s*"purpose")', r'\1,\n\2', s)
open(p, "w").write(s)
PY2
  fi

  WEB_OK[$i]=1
  rm -f "$STAGE_TMP/$ASSET" "$STAGE_TMP/SHA256SUMS.txt"
done

# Copy the committed icons/heroes into the generated site.
if [[ -d "$ASSETS_DIR" ]]; then
  if [[ -d "$ASSETS_DIR/icons" ]]; then
    cp -a "$ASSETS_DIR/icons" "$STAGE_PUBLIC/" 2>/dev/null || true
  fi
  if [[ -d "$ASSETS_DIR/images" ]]; then
    cp -a "$ASSETS_DIR/images" "$STAGE_PUBLIC/" 2>/dev/null || true
  fi
fi

# Generate landing page.
log "Generating landing page"
INDEX="$STAGE_PUBLIC/index.html"
{
  cat <<'HTML'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Crafting Apps: open-source creative tools</title>
  <style>
    :root {
      --bg:#f2f1ee; --bg-raised:#faf9f7; --bg-sunken:#e9e8e4;
      --ink:#101014; --ink-strong:#000; --muted:#1010149e; --faint:#1010146b;
      --line:#10101429; --line-strong:#10101466; --accent:#2d81ff; --accent-ink:#1659c4;
      --invert-bg:#101014; --invert-fg:#f2f1ee;
      color-scheme: light;
    }
    @media (prefers-color-scheme: dark) {
      :root:not([data-theme]) {
        --bg:#121316; --bg-raised:#101014; --bg-sunken:#060607;
        --ink:#f2f1ee; --ink-strong:#fff; --muted:#f2f1ee99; --faint:#f2f1ee61;
        --line:#f2f1ee26; --line-strong:#f2f1ee66; --accent:#2d81ff; --accent-ink:#74aaff;
        --invert-bg:#fff; --invert-fg:#0b0b0c;
        color-scheme: dark;
      }
    }
    :root[data-theme="dark"] {
      --bg:#121316; --bg-raised:#101014; --bg-sunken:#060607;
      --ink:#f2f1ee; --ink-strong:#fff; --muted:#f2f1ee99; --faint:#f2f1ee61;
      --line:#f2f1ee26; --line-strong:#f2f1ee66; --accent:#2d81ff; --accent-ink:#74aaff;
      --invert-bg:#fff; --invert-fg:#0b0b0c;
      color-scheme: dark;
    }
    :root[data-theme="light"] {
      color-scheme: light;
    }
    * { box-sizing: border-box; }
    body { margin: 0; font-family: system-ui, -apple-system, "Segoe UI", Roboto, sans-serif;
      background: var(--bg); color: var(--ink); }
    a { color: inherit; text-decoration: none; }
    .site-header { border-bottom: 1px solid var(--line); background: var(--bg);
      position: sticky; top: 0; z-index: 50; }
    .site-header-inner { max-width: 1280px; margin: 0 auto; padding: 0 24px;
      height: 56px; display: flex; align-items: center; justify-content: space-between;
      border-left: 1px solid var(--line); border-right: 1px solid var(--line); }
    .site-title { font-weight: 600; letter-spacing: -.02em; color: var(--ink-strong);
      font-size: 1.05rem; }
    .theme-btn { display: inline-flex; align-items: center; gap: 6px; height: 32px;
      padding: 0 12px; border: 1px solid var(--line-strong); background: var(--bg);
      color: var(--ink); font-family: ui-monospace, monospace; font-size: 11px;
      letter-spacing: .12em; text-transform: uppercase; cursor: pointer; }
    .theme-btn:hover { border-color: var(--ink); }
    .frame { max-width: 1280px; margin: 0 auto; border-left: 1px solid var(--line);
      border-right: 1px solid var(--line); position: relative; }
    .inner { padding: 0 24px; }
    .top-rule { position: absolute; top: 0; left: 0; right: 0; height: 1px;
      background: var(--line); z-index: 20; }
    .tick { pointer-events: none; width: 11px; height: 11px; position: absolute; }
    .tick:before, .tick:after { content: ""; background: var(--line-strong); position: absolute; }
    .tick:before { width: 1px; top: 0; bottom: 0; left: 5px; }
    .tick.tick-half:before { top: 5px; }
    .tick:after { height: 1px; top: 5px; left: 0; right: 0; }

    /* Section 01 */
    .s1 { padding: 56px 0; border-bottom: 1px solid var(--line); }
    .s1-row { display: block; }
    @media (min-width: 1280px) { .s1-row { display: flex; align-items: center; justify-content: space-between; gap: 48px; } }
    .s1-text { min-width: 0; }
    .eyebrow { font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: 11px;
      letter-spacing: .12em; text-transform: uppercase; color: var(--faint); }
    .eyebrow .num { color: var(--faint); }
    h1 { font-size: clamp(2rem, 5vw, 3.5rem); line-height: 1.02; letter-spacing: -.035em;
      margin: 16px 0; font-weight: 500; color: var(--ink-strong); }
    h1 .accent { color: var(--accent-ink); white-space: nowrap; }
    .lead { max-width: 560px; color: var(--muted); line-height: 1.5; margin: 16px 0 24px; font-size: 1.05rem; }
    .btns { display: flex; flex-wrap: wrap; gap: 12px; margin-top: 24px; }
    .btn { display: inline-flex; align-items: center; gap: 8px; height: 44px; padding: 0 20px;
      border: 1px solid var(--line-strong); background: var(--bg); color: var(--ink);
      font-family: ui-monospace, monospace; font-size: 11px; letter-spacing: .12em;
      text-transform: uppercase; }
    .btn:hover { border-color: var(--ink); }
    .btn.primary { background: var(--invert-bg); color: var(--invert-fg); border-color: var(--invert-bg); }

    .icon-grid { margin-top: 32px; display: grid; grid-template-columns: repeat(4, 1fr);
      gap: 12px 8px; }
    @media (min-width: 640px) { .icon-grid { grid-template-columns: repeat(7, 1fr); gap: 12px 16px; } }
    @media (min-width: 1280px) { .icon-grid { margin-top: 0; width: 480px; flex-shrink: 0;
      display: flex; flex-wrap: wrap; justify-content: center; gap: 12px 20px; } }
    .icon-tile { display: flex; flex-direction: column; align-items: center; gap: 6px;
      width: 72px; }
    @media (min-width: 640px) { .icon-tile { width: 80px; } }
    .icon-tile img { width: 56px; height: 56px; border-radius: 12px; object-fit: cover;
      box-shadow: 0 6px 14px rgba(0,0,0,.2); transition: transform .25s ease; }
    @media (min-width: 640px) { .icon-tile img { width: 80px; height: 80px; } }
    .icon-tile:hover img { transform: translateY(-4px); }
    .icon-tile .fallback { width: 56px; height: 56px; border-radius: 12px; display: flex;
      align-items: center; justify-content: center; background: var(--invert-bg);
      color: var(--invert-fg); font-weight: 700; font-size: 1.3rem; }
    @media (min-width: 640px) { .icon-tile .fallback { width: 80px; height: 80px; } }
    .icon-tile span { font-size: 12px; font-weight: 500; color: var(--muted); }
    .icon-tile:hover span { color: var(--accent-ink); }

    /* Section 02 */
    .sticky-bar { position: sticky; top: 0; z-index: 30; border-top: 1px solid var(--line);
      border-bottom: 1px solid var(--line); background: var(--bg); backdrop-filter: blur(8px); }
    .sticky-inner { display: flex; align-items: center; justify-content: space-between;
      gap: 16px; padding: 12px 24px; max-width: 1280px; margin: 0 auto; }
    .sticky-title { font-family: ui-monospace, monospace; font-size: 11px; letter-spacing: .12em;
      text-transform: uppercase; color: var(--muted); }
    .sticky-title .num { color: var(--faint); margin-right: 8px; }
    .sticky-sub { font-family: ui-monospace, monospace; font-size: 11px; letter-spacing: .12em;
      text-transform: uppercase; color: var(--faint); display: none; }
    @media (min-width: 640px) { .sticky-sub { display: block; } }

    .lineup { display: grid; grid-template-columns: 1fr; gap: 1px; background: var(--line); }
    @media (min-width: 640px) { .lineup { grid-template-columns: repeat(2, 1fr); } }
    @media (min-width: 1280px) { .lineup { grid-template-columns: repeat(4, 1fr); } }

    .card { background: var(--bg); display: flex; flex-direction: column; min-height: 100%; }
    .card-head { display: flex; align-items: center; justify-content: space-between;
      gap: 12px; padding: 12px 20px; border-bottom: 1px solid var(--line); }
    .card-num { font-family: ui-monospace, monospace; font-size: 12px; font-weight: 700;
      background: var(--accent-ink); color: var(--invert-fg); padding: 2px 8px; }
    @media (prefers-color-scheme: dark) { .card-num { color: #000; } }
    .card-cat { font-family: ui-monospace, monospace; font-size: 11px; letter-spacing: .1em;
      text-transform: uppercase; color: var(--faint); white-space: nowrap; overflow: hidden;
      text-overflow: ellipsis; }
    .card-hero { aspect-ratio: 16/10; overflow: hidden; background: var(--bg-sunken); position: relative; z-index: 1; }
    .card-icon { position: relative; z-index: 2; }
    .card-hero img { width: 100%; height: 100%; object-fit: cover; display: block;
      transition: transform .5s ease; }
    .card:hover .card-hero img { transform: scale(1.03); }
    .card-body { padding: 0 20px 20px; flex: 1; display: flex; flex-direction: column; }
    .card-icon { width: 72px; height: 72px; border-radius: 14px; margin-top: -36px;
      box-shadow: 0 6px 14px rgba(0,0,0,.28); background: var(--bg-raised); object-fit: cover;
      border: 1px solid var(--line); }
    .card-title { font-size: 1.6rem; font-weight: 500; letter-spacing: -.02em; margin: 14px 0 6px;
      color: var(--ink-strong); }
    .card-version { font-family: ui-monospace, monospace; font-size: .85rem; font-weight: 400;
      letter-spacing: 0; color: var(--faint); margin-left: 6px; vertical-align: middle; }
    .card-desc { color: var(--muted); line-height: 1.5; margin: 0 0 12px; font-size: .95rem; }
    .badges { display: flex; flex-wrap: wrap; gap: 6px; margin: 8px 0 16px; }
    .badge { font-family: ui-monospace, monospace; font-size: 10px; letter-spacing: .1em;
      text-transform: uppercase; padding: 2px 8px; border: 1px solid var(--line); color: var(--muted); }
    .badge.status { border-color: var(--line-strong); color: var(--ink); }
    .launch { margin-top: auto; font-family: ui-monospace, monospace; font-size: 11px;
      letter-spacing: .12em; text-transform: uppercase; color: var(--muted);
      display: inline-flex; align-items: center; gap: 6px; }
    .card:hover .launch { color: var(--ink); }

    /* Apps without a web build yet stay visible, but are not clickable. */
    /* Stub/native-only apps stay visible, greyed out, but link to their
       GitHub releases page instead of a web build. */
    .icon-tile.disabled, .card.disabled { opacity: .55; }
    .icon-tile.disabled:hover, .card.disabled:hover { opacity: .8; }
    .icon-tile.disabled img, .card.disabled .card-hero img { filter: grayscale(1); }
    .icon-tile.disabled:hover img, .card.disabled:hover .card-hero img { transform: none; }
    .icon-tile.disabled:hover span { color: var(--accent-ink); }
    .card.disabled .card-num { background: var(--line-strong); }
    .badge.unavailable { border-color: var(--line-strong); color: var(--faint); }

    footer { border-top: 1px solid var(--line); padding: 32px 24px; text-align: center;
      color: var(--faint); font-size: 13px; }
    footer a { color: var(--ink); }
  </style>
</head>
<body>
  <header class="site-header">
    <div class="site-header-inner">
      <span class="site-title">Use Craft Apps</span>
      <button id="theme-toggle" class="theme-btn" type="button" aria-label="Toggle theme">Theme</button>
    </div>
  </header>
  <div class="frame">
    <div class="top-rule"></div>
    <span class="tick tick-half" style="top:-5px;left:-6px;"></span>
    <span class="tick tick-half" style="top:-5px;right:-6px;"></span>
  <section class="s1">
    <div class="inner">
      <div class="s1-row">
        <div class="s1-text">
          <p class="eyebrow"><span class="num">01</span> Crafting Apps</p>
HTML
  APP_COUNT="${#SLUGS[@]}"
  if (( APP_COUNT <= ${#APP_COUNT_WORDS[@]} )); then
    APP_COUNT_TEXT="${APP_COUNT_WORDS[$APP_COUNT]}"
  else
    APP_COUNT_TEXT="$APP_COUNT"
  fi
  if (( APP_COUNT == 1 )); then APP_COUNT_NOUN="app"; else APP_COUNT_NOUN="apps"; fi
  printf '          <h1>%s %s. <span class="accent">One craft.</span></h1>\n' "$APP_COUNT_TEXT" "$APP_COUNT_NOUN"
  cat <<'HTML'
          <p class="lead">Image editing, vector illustration, video, photography, PDFs, motion graphics,
            page layout, interface design, word processing, audio, presentations, CAD and spreadsheets.
            Native, open-source apps, built in Rust and free to use.
            This page launches the web builds.</p>
          <div class="btns">
            <a class="btn" href="https://github.com/storytold" target="_blank" rel="noopener">ArtCraft on GitHub</a>
            <a class="btn" href="https://github.com/tangency-labs/solidcraft" target="_blank" rel="noopener">SolidCraft on GitHub</a>
          </div>
        </div>
        <div class="icon-grid">
HTML
  for i in "${!SLUGS[@]}"; do
    slug="${SLUGS[$i]}"
    name="${NAMES[$i]}"
    owner="$(app_owner "$slug")"
    if [[ -f "$STAGE_PUBLIC/icons/$slug.webp" ]]; then icon_file="$slug.webp"; elif [[ -f "$STAGE_PUBLIC/icons/$slug.svg" ]]; then icon_file="$slug.svg"; else icon_file="$slug.webp"; fi
    icon_img="<img src=\"./icons/$icon_file\" alt=\"$name\" onerror=\"this.outerHTML='<div class=&quot;fallback&quot;>${name:0:1}</div>'\">"
    if (( WEB_OK[$i] )); then
      printf '          <a class="icon-tile" href="./%s/" title="Launch %s">%s<span>%s</span></a>\n' "$slug" "$name" "$icon_img" "$name"
    else
      printf '          <a class="icon-tile disabled" href="https://github.com/%s/%s/releases" target="_blank" rel="noopener" title="Web build not available; view releases on GitHub">%s<span>%s</span></a>\n' "$owner" "$slug" "$icon_img" "$name"
    fi
  done
  cat <<'HTML'
        </div>
      </div>
    </div>
  </section>

  <div class="sticky-bar">
    <span class="tick tick-half" style="top:-5px;left:-6px;"></span>
    <span class="tick tick-half" style="top:-5px;right:-6px;"></span>
    <div class="sticky-inner">
      <p class="sticky-title"><span class="num">02</span> / The lineup</p>
      <p class="sticky-sub">Pick a craft to explore</p>
    </div>
  </div>

  <div class="inner" style="padding-top:0;padding-bottom:48px;">
    <div class="lineup">
HTML
  for i in "${!SLUGS[@]}"; do
    slug="${SLUGS[$i]}"
    name="${NAMES[$i]}"
    cat="${DESCS[$i]}"
    long="${LONGS[$i]}"
    status_code="${STATUSES[$i]}"
    tag="${TAGS[$i]}"
    if [[ "$status_code" == "early" ]]; then status_label="Early alpha"; else status_label="In development"; fi
    num=$(printf '%02d' $((i+1)))
    owner="$(app_owner "$slug")"
    if (( WEB_OK[$i] )); then
      printf '      <a class="card" href="./%s/">\n' "$slug"
      version_text="$tag"
    else
      printf '      <a class="card disabled" href="https://github.com/%s/%s/releases" target="_blank" rel="noopener">\n' "$owner" "$slug"
      version_text="${tag:-Web soon}"
    fi
    printf '        <div class="card-head"><span class="card-num">%s</span><span class="card-cat">%s</span></div>\n' "$num" "$cat"
    printf '        <div class="card-hero">'
    if [[ -f "$STAGE_PUBLIC/images/apps/$slug/hero.webp" ]]; then
      printf '<img src="./images/apps/%s/hero.webp" alt="%s" loading="lazy">' "$slug" "$name"
    elif [[ -f "$STAGE_PUBLIC/images/apps/$slug/hero.jpg" ]]; then
      printf '<img src="./images/apps/%s/hero.jpg" alt="%s" loading="lazy">' "$slug" "$name"
    fi
    printf '</div>\n'
    printf '        <div class="card-body">\n'
    if [[ -f "$STAGE_PUBLIC/icons/$slug.webp" ]]; then icon_file="$slug.webp"; elif [[ -f "$STAGE_PUBLIC/icons/$slug.svg" ]]; then icon_file="$slug.svg"; else icon_file="$slug.webp"; fi
    printf '          <img class="card-icon" src="./icons/%s" alt="%s" onerror="this.style.display='\''none'\''">\n' "$icon_file" "$name"
    printf '          <h3 class="card-title">%s <span class="card-version">%s</span></h3>\n' "$name" "$version_text"
    printf '          <p class="card-desc">%s</p>\n' "$long"
    if (( WEB_OK[$i] )); then
      printf '          <div class="badges"><span class="badge status">%s</span><span class="badge">Installers ready</span><span class="badge">macOS</span><span class="badge">Windows</span><span class="badge">Linux</span><span class="badge">Web</span></div>\n' "$status_label"
      printf '          <span class="launch">Launch %s →</span>\n' "$name"
    else
      printf '          <div class="badges"><span class="badge status">%s</span><span class="badge">Installers ready</span><span class="badge">macOS</span><span class="badge">Windows</span><span class="badge">Linux</span><span class="badge unavailable">Web build unavailable</span></div>\n' "$status_label"
      printf '          <span class="launch">View releases on GitHub →</span>\n'
    fi
    printf '        </div>\n'
    printf '      </a>\n'
  done
  cat <<'HTML'
    </div>
  </div>

  <footer style="position:relative;">
    <span class="tick tick-half" style="top:-5px;left:-6px;"></span>
    <span class="tick tick-half" style="top:-5px;right:-6px;"></span>
    Craft Apps web builds, auto-updated from GitHub releases.
    &nbsp;·&nbsp;
    Deployed with
    <a href="https://github.com/liyu1981/deploy-usecraftapps" target="_blank" rel="noopener">github.com/liyu1981/deploy-usecraftapps</a>
  </footer>
  </div>
  <script>
  (function () {
    var root = document.documentElement;
    var btn = document.getElementById('theme-toggle');
    var saved = null;
    try { saved = localStorage.getItem('theme'); } catch (e) {}
    if (saved === 'light' || saved === 'dark') root.setAttribute('data-theme', saved);
    function isDark() {
      var t = root.getAttribute('data-theme');
      if (t === 'dark') return true;
      if (t === 'light') return false;
      return window.matchMedia('(prefers-color-scheme: dark)').matches;
    }
    function sync() { btn.textContent = isDark() ? 'Light' : 'Dark'; }
    btn.addEventListener('click', function () {
      var next = isDark() ? 'light' : 'dark';
      root.setAttribute('data-theme', next);
      try { localStorage.setItem('theme', next); } catch (e) {}
      sync();
    });
    sync();
  })();
  </script>
</body>
</html>
HTML
} > "$INDEX"

# Generate _headers for Netlify/Cloudflare Pages.
HEADERS_FILE="$STAGE_PUBLIC/_headers"
cat > "$HEADERS_FILE" <<'HEADERS'
/*
  X-Content-Type-Options: nosniff

/*.wasm
  Content-Type: application/wasm

/
  Cache-Control: no-cache

/index.html
  Cache-Control: no-cache

/*/index.html
  Cache-Control: no-cache

/*/app/*-web.js
  Cache-Control: no-cache

/*/app/parts.txt
  Cache-Control: no-cache

/*/app/*.part-*
  Content-Type: application/octet-stream
  Cache-Control: public, max-age=31536000, immutable

/*-web-boot-*
  Cache-Control: public, max-age=31536000, immutable

/*/fonts/manifest.txt
  Cache-Control: no-cache
HEADERS

# Write version metadata (only --update writes pins; --build never mutates them).
if [[ "$MODE" == "update" ]]; then
  printf '%s\n' "${META_LINES[@]}" > "$VERSIONS_FILE.tmp"
  printf '%s\n' "${REF_LINES[@]}" > "$REFS_FILE.tmp"
fi

if [[ -e "$PUBLIC_DIR" && ! -d "$PUBLIC_DIR" ]]; then
  die "$PUBLIC_DIR exists but is not a directory"
fi
OLD_DIR=""
if [[ -d "$PUBLIC_DIR" ]]; then
  OLD_DIR="$(mktemp -d "$ROOT_DIR/.crafts-old.XXXXXX")"
  rmdir "$OLD_DIR"
  mv "$PUBLIC_DIR" "$OLD_DIR"
fi
if ! mv "$STAGE_PUBLIC" "$PUBLIC_DIR"; then
  if [[ -n "$OLD_DIR" ]]; then
    mv "$OLD_DIR" "$PUBLIC_DIR"
  fi
  die "could not move the new site into $PUBLIC_DIR"
fi
STAGE_PUBLIC=""
if [[ "$MODE" == "update" ]]; then
  mv "$VERSIONS_FILE.tmp" "$VERSIONS_FILE"
  mv "$REFS_FILE.tmp" "$REFS_FILE"
fi
if [[ -n "$OLD_DIR" ]]; then
  rm -rf "$OLD_DIR"
fi
OLD_DIR=""

if [[ "$MODE" == "build" ]]; then
  log "Built $PUBLIC_DIR from the pinned releases in $VERSIONS_FILE"
  exit 0
fi

NEW_VERSIONS="$(cat "$VERSIONS_FILE")"
BUMPED=false
if [[ "$OLD_VERSIONS" != "$NEW_VERSIONS" ]]; then
  BUMPED=true
fi

RELEASE_TAG=""
if $BUMPED; then
  RELEASE_TAG="v$(sha256_file "$VERSIONS_FILE" | cut -c1-12)"
  log "Craft app version(s) changed; release tag: $RELEASE_TAG"
fi

if $NOPUSH; then
  log "Pins recorded in $VERSIONS_FILE and $REFS_FILE (not committing or pushing)"
  printf '\nNext steps:\n'
  printf '  git add .craft-versions .craft-refs crafts.txt assets\n'
  printf '  git commit -m "Update Craft apps web"\n'
  printf '  git tag %s && git push --follow-tags\n' "${RELEASE_TAG:-v<tag>}"
  exit 0
fi

if $BUMPED; then
  if git -C "$ROOT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if git -C "$ROOT_DIR" remote get-url origin >/dev/null 2>&1; then
      ( cd "$ROOT_DIR" && \
        git add -A -- crafts.txt .craft-versions .craft-refs assets 2>/dev/null || true; \
        if ! git diff --cached --quiet 2>/dev/null; then \
          git commit -m "Update Craft apps web" >/dev/null 2>&1 || true; \
        fi; \
        git tag -a "$RELEASE_TAG" -m "Craft apps update" >/dev/null 2>&1 || true; \
        git push origin HEAD >/dev/null 2>&1 || true; \
        git push origin "$RELEASE_TAG" >/dev/null 2>&1 || true )
      log "Tagged and pushed release $RELEASE_TAG"
    else
      warn "no git origin remote; create and push the tag manually: git tag $RELEASE_TAG && git push origin $RELEASE_TAG"
    fi
  else
    warn "not a git repository; create and push the tag manually: git tag $RELEASE_TAG && git push origin $RELEASE_TAG"
  fi
fi

log "All Craft apps are now in public/"
log "Recorded release details in .craft-versions (.craft-refs holds the upstream commits)"
