FROM golang:1.26-alpine@sha256:ecb67f987aa1a57794c91d19ade7ae0209f2f0f5496aaef9e6ae85ddf92d02ab AS build
WORKDIR /src
COPY main.go .
ARG VERSION
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w -X main.version=$VERSION" -o /api main.go
FROM scratch
COPY --from=build /api /api
USER 10001:10001
EXPOSE 8080
ENTRYPOINT ["/api"]
