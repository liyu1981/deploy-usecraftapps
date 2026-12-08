# Use Craft Apps: self deploy or host craft web apps

<p align="center">
  <img src="https://raw.githubusercontent.com/liyu1981/deploy-usecraftapps/main/preview-thumbnail.png" alt="Use Craft Apps preview" />
</p>

<p align="center">
  <b>Try it out live:</b> <a href="https://usecraftapps.liyu1981.xyz">https://usecraftapps.liyu1981.xyz</a> — a hosted preview of the Craft Apps suite, no install required.
</p>

A static, self-hosted copy of the web builds of the [Craft Apps](https://getartcraft.com/apps)
suite (PhotoCraft, VectorCraft, LightCraft, …), kept up to date from the official GitHub
releases and ready to self host or deploy on cloud (Vercel, Netlify, Cloudflare Pages, …).

> **Auto-synced daily.** This repository automatically syncs with upstream every day to
> keep the craft apps on their newest versions, and creates a new GitHub release in this
> repository whenever any craft app is updated — so you always have a tagged, reproducible
> snapshot to deploy or roll back to.

No large binaries are stored in git. Each app is pinned to an upstream release
tag plus the archive's SHA-256 in `.craft-versions`; `prepare-public.sh` downloads,
verifies and extracts those exact releases into the generated `public/` folder, so
builds are reproducible and the repository stays small.

## Contents

- [Self-hosting](#self-hosting)
  - [Host with Apache or nginx](#host-with-apache-or-nginx)
  - [Host with python3 or php](#host-with-python3-or-php)
  - [Host with Docker](#host-with-docker)
- [Self deploy](#self-deploy)
  - [Cloudflare Pages](#cloudflare-pages-recommended-for-free-tier)
  - [Vercel](#vercel)
  - [Netlify](#netlify)
- [Repository layout](#repository-layout)
- [Update to the latest releases](#update-to-the-latest-releases)
- [Automated updates (cron)](#automated-updates-cron)
- [License](#license)
- [Upstream](#upstream)

## Self-hosting

This repository tracks only the pinned upstream release tags and checksums. The web
binaries are downloaded from the official GitHub releases at build time, never stored
in git. After cloning, build and serve `public/`:

```sh
git clone https://github.com/liyu1981/deploy-usecraftapps.git
cd deploy-usecraftapps
./prepare-public.sh          # downloads the pinned releases into public/
```

`public/` is now a complete static site. Point any HTTP server at it. The first
run downloads roughly 550 MB of release archives (cached in `.craft-cache/` for
later builds).

### Host with Apache or nginx

Use `public/` as the document root. The per-app `.htaccess` files shipped in each
subfolder handle MIME types and caching; make sure `AllowOverride` is enabled:

```apache
<VirtualHost *:80>
    DocumentRoot /path/to/deploy-usecraftapps/public
    <Directory /path/to/deploy-usecraftapps/public>
        AllowOverride All
        Require all granted
    </Directory>
</VirtualHost>
```

For nginx, serve the folder statically and set the WebAssembly MIME type (nginx may not
include it by default):

```nginx
server {
    listen 80;
    root /path/to/deploy-usecraftapps/public;
    location / {
        try_files $uri $uri/ =404;
    }
    location ~* \.wasm$ {
        types { application/wasm wasm; }
        add_header Cache-Control "public, max-age=31536000, immutable";
    }
}
```

### Host with python3 or php

For a quick local or small self-hosted server:

```sh
./dev.sh          # serves public/ on http://0.0.0.0:8765/
./dev.sh 8080     # custom port
```

or directly:

```sh
python3 -m http.server 8765 --directory public
php -S 0.0.0.0:8765 -t public
```

No build step is required; the site runs entirely in the browser.

### Host with Docker

Pre-built images are published to the GitHub Container Registry whenever a
release is tagged (see `.github/workflows/docker-publish.yml` and
`.github/workflows/release.yml`). Each release tag is `v<hash>` and matches the
Craft app versions recorded in `.craft-versions`.

Pull and run the latest release:

```sh
docker pull ghcr.io/liyu1981/deploy-usecraftapps:latest
docker run --rm -p 8080:80 ghcr.io/liyu1981/deploy-usecraftapps:latest
```

Or pin a specific release tag:

```sh
docker pull ghcr.io/liyu1981/deploy-usecraftapps:v<hash>
docker run --rm -p 8080:80 ghcr.io/liyu1981/deploy-usecraftapps:v<hash>
```

Release notes list the exact Craft app versions and SHA-256 checksums shipped in
that image. See the repository's **Releases** page for details.

To build the image yourself, just build it; the Dockerfile downloads and
verifies the pinned releases in a builder stage (nothing has to be prepared
up front):

```sh
docker build -t use-craft-apps .
docker run --rm -p 8080:80 use-craft-apps
```

Open http://localhost:8080/. The image uses nginx on Alpine and serves `public/`
with the WebAssembly MIME type and sensible cache headers.

To deploy the container elsewhere, push it to a registry and run it on any
container host (Docker Compose, Kubernetes, a VPS, etc.):

```sh
docker tag use-craft-apps registry.example.com/use-craft-apps:latest
docker push registry.example.com/use-craft-apps:latest
```

The container listens on port 80 and needs no environment variables. Put an
HTTPS reverse proxy or load balancer in front of it for WebGPU/clipboard
support.

## Self deploy

### Cloudflare Pages (recommended for free tier)

Deploys are **manual and tag-exact**. In GitHub, open
**Actions → Deploy to Cloudflare Pages → Run workflow**, enter a release tag (or
leave it blank for the latest one); the workflow checks out that tag, builds the
site from its pinned upstream releases, and uploads it with Wrangler (Direct
Upload).

One-time setup:

1. Create a Cloudflare Pages project with **Direct Upload** (do *not* connect it
to Git, so it does not rebuild on every push). Attach your custom domain there.
2. Add the repository secrets `CLOUDFLARE_API_TOKEN` (Account → Cloudflare
   Pages: Edit) and `CLOUDFLARE_ACCOUNT_ID`.
3. Run the **Deploy to Cloudflare Pages** workflow for the tag you want live.

`prepare-cloudflare.sh` builds `public/`, copies it into the gitignored
`workspace/public/` folder, splits any `*_bg.wasm` above 20 MB into chunks of at
most 20 MB, and installs a small client-side bootstrap (`stitch-bootstrap.js`). The bootstrap fetches the chunks sequentially and
  stitches them back into one `ArrayBuffer` before `WebAssembly` instantiation.
- This keeps every file under Cloudflare Pages' 25 MB per-file limit, avoids R2
  and Functions, and stays within the free tier with no per-request operation
  caps. Split chunks are immutable (their names carry the WASM content hash);
  manifests and the bootstrap are served with `no-cache`.

#### How the splitting/stitching works

1. **Build time:** oversized `*_bg.wasm` files are split with
   `split -b 20971520` into `foo_bg.wasm.000`, `.001`, … and a
   `foo_bg.wasm.manifest` lists the chunks.
2. **Runtime:** the bootstrap overrides `fetch`; when the app requests
   `foo_bg.wasm`, it fetches the manifest, downloads the chunks sequentially,
   concatenates them, and returns a `Response` with
   `Content-Type: application/wasm`. Existing loaders (`init`,
   `compileStreaming`, custom URL loaders) work unchanged.
3. `photocraft` keeps its native parts scheme, which is already
   Cloudflare-safe.

### Vercel

[![Deploy with Vercel](https://vercel.com/button)](https://vercel.com/new/clone?repository-url=https%3A%2F%2Fgithub.com%2Fliyu1981%2Fdeploy-usecraftapps)

#### Option A — Vercel dashboard (recommended)

1. Push this repository to GitHub/GitLab/Bitbucket.
2. In Vercel, choose **Add New → Project** and import the repository.
3. Configure:
   - **Framework Preset:** Other
   - **Build Command:** `bash prepare-public.sh` (also set in `vercel.json`)
   - **Output Directory:** `public` (also set in `vercel.json`)
   - **Install Command:** leave empty
4. Click **Deploy**.

`prepare-public.sh` runs during the build and downloads the pinned upstream
release archives into `public/`, verifying each against the SHA-256 recorded in
`.craft-versions`.

Every push to the production branch redeploys automatically. To update the Craft apps later,
run `./update-crafts.sh`, commit, and push.

#### Option B — Vercel CLI

The Vercel CLI uploads your local working tree, so build `public/` first:

```sh
./prepare-public.sh
npm i -g vercel
vercel          # preview deployment
vercel --prod   # production deployment
```

#### Notes

- `vercel.json` sets long-lived immutable caching for hashed assets and `no-cache` for
  entry files such as `index.html`. Keep those headers if you customize the config.
- The site must be served over HTTPS for WebGPU and clipboard access; Vercel provides HTTPS
  automatically. Over plain HTTP the editors fall back to WebGL2.
- No SPA rewrite/fallback is configured on purpose: missing files should return a real 404.
- The upstream releases also include `_headers`, `.htaccess`, `README.md`, and `HOSTING.md`.
  They are copied into each app's subfolder for reference and portability; Vercel ignores
  `_headers` and `.htaccess`.
- **Storage/egress caution:** the site ships large WebAssembly binaries. Reduce the number
  of retained deployments in your Vercel project settings to save deployment storage, and
  monitor bandwidth/egress usage, since each visitor downloads these large assets.

### Netlify

[![Deploy to Netlify](https://www.netlify.com/img/deploy/button.svg)](https://app.netlify.com/start/deploy?repository=https://github.com/liyu1981/deploy-usecraftapps)

Use the included `netlify.toml`:

- **Build command:** `bash prepare-public.sh`
- **Publish directory:** `public`
- `prepare-public.sh` downloads and verifies the pinned upstream releases; no LFS
  settings are needed.
- **Storage/egress caution:** the site ships large WebAssembly binaries. Reduce retained
  deploy history to save storage and monitor bandwidth/egress usage.

## Repository layout

| Path | Purpose |
|---|---|
| `public/` | Generated static site. Not committed; rebuilt by `prepare-public.sh`. |
| `crafts.txt` | List of craft apps (slug, display name, description) to deploy. |
| `.craft-versions` | Pinned upstream release tag and archive SHA-256 per app (frozen format: tag names derive from it). |
| `.craft-refs` | Upstream commit each pinned tag points at (provenance only). |
| `assets/` | Small committed icons/hero images used by the landing page. |
| `patches/` | Per-app PWA/index.html fixes applied after extraction. |
| `update-crafts.sh` | `--build` materialises `public/` from the pins; default refreshes the pins and tags a release. |
| `prepare-public.sh` | Build entrypoint used by all deploy targets (CI, Vercel, Netlify, Docker). |
| `prepare-cloudflare.sh` | Builds and splits oversized WASM for Cloudflare Pages. |
| `cron-update.sh` | Pulls, refreshes pins, commits, tags and pushes automatically (for cron). |
| `scripts/rewrite-history.sh` | One-off migration that drops LFS objects from history. |
| `vercel.json` | Tells Vercel to serve `public/` and sets the required cache/MIME headers. |
| `dev.sh` | Local preview server (`./dev.sh [port]`, builds `public/` if missing). |

## Update to the latest releases

Requirements: `bash`, `curl`, `unzip`, and `sha256sum` (or `shasum`).

```sh
./update-crafts.sh                       # pin the latest upstream releases, then build
./update-crafts.sh photocraft v0.16.0    # pin one app to a specific release
./update-crafts.sh --force               # re-download everything, even when versions are unchanged
./update-crafts.sh --no-push             # update pins + build without commit/tag/push
./update-crafts.sh --build               # build public/ from the current pins (offline-friendly)
```

In update mode the script:

1. Resolves the latest release tag for each app from GitHub (or uses the tag you pass).
2. Downloads `<app>-web-<version>.zip` into `.craft-cache/` and verifies it against the
   release's `SHA256SUMS.txt` (falling back to the downloaded file's hash).
3. Records the tag + SHA-256 in `.craft-versions` and the upstream commit in `.craft-refs`.
4. Rebuilds `public/` with one subfolder per app plus a landing page.
5. Commits only the metadata, creates a `v<hash>` tag and pushes (unless `--no-push`).

Review and commit the result manually when using `--no-push`:

```sh
git add .craft-versions .craft-refs crafts.txt assets
git commit -m "Update Craft apps web"
git push --follow-tags
```

Builds never mutate the pins: `prepare-public.sh` runs `--build`, which downloads the
exact pinned releases, verifies each SHA-256, and fails loudly if an upstream asset was
replaced or removed.

## Automated updates (cron)

`cron-update.sh` pulls `origin`, checks for new Craft releases, commits the result, and
pushes only when something changed. Configure an `origin` remote and git identity first, then
install it with `crontab -e` (adjust the path; this runs daily at 04:00):

```cron
0 4 * * * /home/yli/deploy-usecraftapps/cron-update.sh >> /home/yli/craft-update.log 2>&1
```

Each push of a new `v<hash>` tag triggers the release notes and the tagged Docker
image build. Cloudflare Pages deploys are manual (see above), so you decide when a
tag goes live. Vercel/Netlify deployments follow their own branch settings.

## License

Each Craft app keeps its upstream license; see `public/<app>/LICENSE-MIT` and
`public/<app>/LICENSE-APACHE`. This repository (landing page, scripts, and
configuration) is licensed under the [MIT License](LICENSE).

## Upstream

- Source and releases: <https://github.com/storytold>
- App catalog: <https://getartcraft.com/apps>
- Licenses: `public/<app>/LICENSE-MIT`, `public/<app>/LICENSE-APACHE`
