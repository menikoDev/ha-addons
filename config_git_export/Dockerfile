# Plain Alpine: the add-on needs no Supervisor tools (bashio, s6).
FROM alpine:3.21

# gitleaks is not in stable Alpine repos, so take the official release
# binary and check it against the checksum published with the release.
ARG GITLEAKS_VERSION=8.30.1
RUN set -eu; \
    apk add --no-cache bash git jq ca-certificates; \
    apk add --no-cache --virtual .fetch curl; \
    case "$(uname -m)" in \
      aarch64) A=arm64; S=e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080 ;; \
      x86_64)  A=x64;   S=551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb ;; \
      *) echo "unsupported arch $(uname -m)"; exit 1 ;; \
    esac; \
    curl -fsSL -o /tmp/gitleaks.tgz \
      "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_linux_${A}.tar.gz"; \
    echo "$S  /tmp/gitleaks.tgz" | sha256sum -c -; \
    tar -xzf /tmp/gitleaks.tgz -C /usr/local/bin gitleaks; \
    rm /tmp/gitleaks.tgz; \
    apk del .fetch; \
    gitleaks version

COPY export.sh run.sh /
RUN chmod 755 /export.sh /run.sh

CMD [ "/run.sh" ]
