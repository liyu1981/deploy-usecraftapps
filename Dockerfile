# syntax=docker/dockerfile:1
#
# Build the site from the pinned upstream releases, then serve it with nginx.
# No binaries are stored in git: the builder downloads and verifies them.
#
#   docker build -t use-craft-apps .
#   docker run --rm -p 8080:80 use-craft-apps
#
FROM debian:bookworm-slim AS builder

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates curl unzip python3 patch \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src
COPY . /src

# Cached release archives (.craft-cache) are reused across builds when present.
RUN bash prepare-public.sh

FROM nginx:alpine

COPY --from=builder /src/public/ /usr/share/nginx/html/
COPY nginx.conf /etc/nginx/conf.d/default.conf

EXPOSE 80

CMD ["nginx", "-g", "daemon off;"]
