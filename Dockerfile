# Build on the host with `zig build -Doptimize=ReleaseSafe -Dtarget=<arch>-linux-musl`, then:
#   docker build --build-arg BIN=zig-out/bin/mixarr -t mixarr .
FROM alpine:3.22
RUN apk add --no-cache ffmpeg tini
ARG BIN=zig-out/bin/mixarr
COPY ${BIN} /usr/local/bin/mixarr
ENV MIXARR_DATA=/config
VOLUME /config
EXPOSE 7880 7881
ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/mixarr"]
CMD ["serve"]
