# HolmesGPT with Teleport's tsh added, so the agent can reach Kubernetes
# through Teleport. Nothing else changes in the HolmesGPT image.
#
# The HolmesGPT image is Alpine (musl libc); tsh is built for glibc. The
# glibc libraries from Teleport's own image go in /opt/glibc, and tsh is
# pointed at them, so nothing else in the image uses them.
#
# Built for linux/amd64 and linux/arm64 by .github/workflows/image.yaml.

# Teleport 19.0.2
FROM public.ecr.aws/gravitational/teleport-distroless:19.0.2@sha256:3e9fb51986a4761f6641d2b816a2351b02e4a833456636350f02a2c4a0a1ced1 AS teleport

FROM alpine:3.22@sha256:49340b346798875b5592e5d420241f2f9cfba5f47e62ebb1446a1b34734e898f AS glibc
RUN apk add --no-cache patchelf
COPY --from=teleport /usr/lib/ /src/
COPY --from=teleport /usr/local/bin/tsh /out/tsh
RUN cp -a /src/*-linux-gnu /out/glibc \
 && ln -s "$(basename /out/glibc/ld-linux-*.so.*)" /out/glibc/ld.so \
 && patchelf --set-interpreter /opt/glibc/ld.so --set-rpath /opt/glibc /out/tsh

# HolmesGPT 0.49.0
FROM robustadev/holmes:0.49.0@sha256:e17b24d30afb70d1808fd1c03a6c2520b6e91d3cabde25e88872ccedada5f7e2
COPY --from=glibc /out/glibc /opt/glibc
COPY --from=glibc /out/tsh /usr/local/bin/tsh
