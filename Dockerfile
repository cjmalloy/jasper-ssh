# Unused stage: Dependabot keeps the "-alpine3.24-slim" suffix fixed and only bumps the nginx version,
# so it never moves the image to a new Alpine release. A PR bumping this line means a new Alpine is out:
# update the suffix below to match (if nginx publishes it). BuildKit skips this stage.
FROM alpine:3.24 AS alpine-release

FROM nginx:1.31.10-alpine3.24-slim
RUN apk --no-cache upgrade && apk --no-cache add curl openssh openssh-server
COPY 40-setup-users.sh /docker-entrypoint.d
COPY key-revocation.sh /
COPY healthcheck.sh /
COPY shutdown.sh /
