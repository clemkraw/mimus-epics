# The MIMUS image: mimus, the catalogue, the example scenarios and the documentation.
#
# Built from source by default, for the platform it is built on:
#
#     docker build -t mimus .
#
# The release workflow replaces the `dist` stage with the binaries it has
# already built and tested, so that the image and the release archives carry
# the same mimus, byte for byte:
#
#     docker buildx build --build-context dist=dist/docker \
#         --platform linux/amd64,linux/arm64 .
#
# where dist/docker/amd64/mimus and dist/docker/arm64/mimus are those binaries.

FROM rust:1.99-slim-trixie AS dist
ARG TARGETARCH
WORKDIR /src
COPY . .
RUN rustup toolchain install \
 && cargo build --release --locked --bin mimus \
 && mkdir "/${TARGETARCH}" \
 && cp target/release/mimus "/${TARGETARCH}/mimus"

# Debian rather than a distroless base: a scenario's phase commands run
# through /bin/sh.
FROM debian:trixie-slim
ARG TARGETARCH
LABEL org.opencontainers.image.title="MIMUS" \
      org.opencontainers.image.description="A self-calibrating PVAccess traffic generator for EPICS" \
      org.opencontainers.image.source="https://github.com/clemkraw/mimus-epics" \
      org.opencontainers.image.licenses="MIT"
COPY --from=dist --chmod=0755 /${TARGETARCH}/mimus /usr/local/bin/mimus
COPY catalogue /usr/share/mimus/catalogue
COPY scenarios /usr/share/mimus/scenarios
COPY LICENSE README.md /usr/share/doc/mimus/
COPY docs /usr/share/doc/mimus/docs
# Any unprivileged user: give `--user "$(id -u):$(id -g)"` to write into a
# directory mounted from the host.
USER 10001:10001
WORKDIR /work
EXPOSE 5075/tcp 5076/udp
ENTRYPOINT ["mimus"]
CMD ["--help"]
