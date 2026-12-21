ARG BUILD_FROM
FROM ${BUILD_FROM}

# git to push, gitleaks to scan for secrets, jq to read options
RUN apk add --no-cache bash git gitleaks jq

COPY export.sh run.sh /
RUN chmod 755 /export.sh /run.sh

CMD [ "/run.sh" ]
