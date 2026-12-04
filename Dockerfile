# Unused stages: Dependabot keeps the "-alpine3.24-slim" suffix below fixed and only bumps the nginx version,
# so it gets stuck once nginx moves to a new Alpine release. A PR bumping one of these lines without the
# image below means it is stuck: update the suffix to match. BuildKit skips unused stages.
FROM alpine:3.25 AS alpine-release
FROM docker.io/library/nginx:1.31.10 AS nginx-release

FROM nginx:1.31.10-alpine3.25-slim
RUN apk --no-cache upgrade && apk --no-cache add curl openssh openssh-server
COPY 40-setup-users.sh /docker-entrypoint.d
COPY key-revocation.sh /
COPY healthcheck.sh /
COPY shutdown.sh /
