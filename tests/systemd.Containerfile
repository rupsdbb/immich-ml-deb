# A minimal Debian machine with systemd as PID 1, for the package tests.
ARG SUITE=trixie
FROM docker.io/library/debian:${SUITE}
ARG SUITE
COPY apt-sources.${SUITE} /etc/apt/sources.list.d/debian.sources
COPY apt.conf /etc/apt/apt.conf.d/99local
RUN rm -f /etc/apt/sources.list && apt-get update -qq \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      systemd systemd-sysv dbus ca-certificates curl procps iproute2 sudo \
      dpkg-dev apt-utils gpg gpg-agent gpgv xz-utils lintian python3 faketime >/dev/null \
 && rm -rf /var/lib/apt/lists/* \
 && systemctl mask getty.target console-getty.service systemd-logind.service >/dev/null 2>&1 || true
# Debian's container images forbid maintainer scripts to start or restart services
# (policy-rc.d "exit 101"); a real machine has no such file, and the tests check restarts.
RUN rm -f /usr/sbin/policy-rc.d
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
