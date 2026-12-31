# W6b — the ARM-side bridge daemon (the proven static ARMv7 recipe).
#
#   make build   the static armv7 binary that ships to the MiSTer, with its
#                md5 receipt (the deploy verifies md5sum on both sides)
#   make check   go vet + go test (the protocol smoke, loopback only) + a
#                host build — what CI runs
#   make clean
#
# The daemon never runs a build step on the board: it is cross-compiled here
# and shipped by scp (owner-side; the W6b rules of engagement name the
# directory).

GO ?= go

.PHONY: build check clean

build:
	CGO_ENABLED=0 GOOS=linux GOARCH=arm GOARM=7 $(GO) build -trimpath -o mister_bridge .
	md5sum mister_bridge > mister_bridge.md5

check:
	$(GO) vet ./...
	$(GO) test ./...
	$(GO) build -o mister_bridge.host .
	rm -f mister_bridge.host

clean:
	rm -f mister_bridge mister_bridge.md5 mister_bridge.host
