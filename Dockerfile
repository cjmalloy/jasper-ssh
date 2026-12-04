# Unused stage: Dependabot bumps this on nginx releases as a notification. The real nginx comes from the
# Alpine package below and is updated by rebuilding (apk upgrade). BuildKit skips unused stages.
FROM docker.io/library/nginx:1.31.10 AS nginx-release

FROM alpine:3.25
RUN apk --no-cache upgrade && apk --no-cache add curl nginx openssh openssh-server && \
    sed -i -e '\|^include /etc/nginx/conf.d/\*.conf;|d' -e 's|/etc/nginx/http.d/|/etc/nginx/conf.d/|' /etc/nginx/nginx.conf && \
    rm -rf /etc/nginx/http.d && mkdir -p /etc/nginx/conf.d && \
    ln -sf /dev/stdout /var/log/nginx/access.log && ln -sf /dev/stderr /var/log/nginx/error.log
COPY docker-entrypoint.sh /
COPY 40-setup-users.sh /docker-entrypoint.d/
COPY key-revocation.sh /
COPY healthcheck.sh /
COPY shutdown.sh /
STOPSIGNAL SIGQUIT
ENTRYPOINT ["/docker-entrypoint.sh"]
CMD ["nginx", "-g", "daemon off;"]
