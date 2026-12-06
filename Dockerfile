FROM alpine:3.23.3

RUN apk add --no-cache bash curl jq ca-certificates \
    && update-ca-certificates

COPY deploy.sh /usr/local/bin/deploy.sh

RUN chmod +x /usr/local/bin/deploy.sh

WORKDIR /work
