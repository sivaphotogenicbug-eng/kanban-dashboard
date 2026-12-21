# syntax=docker/dockerfile:1

############################
# Stage 1: build (Node)    #
############################
FROM node:22-alpine AS build
WORKDIR /app

# playwright is a devDependency used only by the smoke-test script;
# skip its ~400 MB browser download during the image build.
ENV PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 \
    CI=true

# Install deps first so this layer is cached until package*.json changes
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund

COPY . .
RUN npm run build


############################
# Stage 2: runtime (nginx) #
############################
# Plain Alpine + the nginx package only. (The official nginx images also
# EXPOSE 80, which cannot be removed — this way 3000 is the only exposed port.)
FROM alpine:3.25 AS runtime

ARG APP_VERSION=dev
LABEL org.opencontainers.image.title="kanban-dashboard" \
      org.opencontainers.image.version="${APP_VERSION}"

# nginx only (no curl/bash/etc.), a dedicated non-root user, no default site
RUN apk add --no-cache nginx \
 && addgroup -S app && adduser -S -G app -H -h /nonexistent -s /sbin/nologin app \
 && rm -rf /etc/nginx/http.d /var/lib/nginx/html \
 && mkdir -p /usr/share/nginx/html

COPY nginx/nginx.conf /etc/nginx/nginx.conf

# Only the built static files go into the final image
COPY --from=build --chown=app:app /app/dist /usr/share/nginx/html
RUN echo "${APP_VERSION}" > /usr/share/nginx/html/version.txt

USER app
EXPOSE 3000

# Healthy only if nginx answers AND serves the real app shell
HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=3 \
  CMD wget -qO- http://127.0.0.1:3000/ | grep -q 'id="root"' || exit 1

STOPSIGNAL SIGQUIT
# -e stderr: log startup errors to stderr instead of /var/log (not writable by app)
ENTRYPOINT ["nginx", "-e", "stderr", "-g", "daemon off;"]
