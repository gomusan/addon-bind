# https://developers.home-assistant.io/docs/add-ons/configuration#add-on-dockerfile
ARG BUILD_FROM=ghcr.io/home-assistant/base:latest
FROM ${BUILD_FROM}

RUN apk add --no-cache bind bind-plugins

# Copy root filesystem
COPY rootfs /

LABEL \
      org.opencontainers.image.title: "Home Assistant Add-on: ISC Bind" \
      org.opencontainers.image.description: "Bind DNS server" \
      org.opencontainers.image.source: "https://github.com/cmsj/addon-bind" \
      org.opencontainers.image.licenses: "Apache License 2.0"