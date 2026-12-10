set shell := ["bash", "-euo", "pipefail", "-c"]
dyn := env('DYN', 'mise exec -- dyn')
dcf := env('DCF', 'mise exec -- dcf')

# Fetch dependencies
deps:
    {{dyn}} get

# Validate all DCF schemas and example stacks
schemas:
    {{dcf}} schema schemas/input.schema.dcf
    {{dcf}} schema schemas/provider.schema.dcf
    {{dcf}} schema schemas/resource_meta.schema.dcf
    {{dcf}} schema schemas/resource.schema.dcf
    {{dcf}} schema schemas/stack.schema.dcf
    {{dcf}} schema schemas/policy.schema.dcf
    {{dcf}} schema schemas/prices.schema.dcf
    {{dcf}} schema schemas/approved.schema.dcf
    {{dcf}} schema schemas/project.schema.dcf
    {{dcf}} schema schemas/test.schema.dcf
    {{dcf}} schema schemas/providers/digitalocean.schema.dcf
    {{dcf}} check examples/local_stack.dcf
    {{dcf}} check examples/prod_stack.dcf
    {{dcf}} check examples/testing/stack.dcf
    {{dcf}} check examples/testing/tests/web.test.dcf

# Typecheck all Dyn packages
check:
    {{dyn}} check .

# Run Dyn unit tests
test: schemas
    {{dyn}} test core
    {{dyn}} test plugins/service_host
    {{dyn}} test plugins/ssh
    {{dyn}} test plugins/door
    {{dyn}} test plugins/aws
    {{dyn}} test plugins/digitalocean

# Build the dam binary and pure-Dyn provider plugins
build:
    mkdir -p build
    {{dyn}} build . --output build/dam
    {{dyn}} build plugins/podman --output build/dam-provider-podman
    {{dyn}} build plugins/ssh --output build/dam-provider-ssh
    {{dyn}} build plugins/cloudflare --output build/dam-provider-cloudflare
    {{dyn}} build plugins/aws --output build/dam-provider-aws
    {{dyn}} build plugins/gcp --output build/dam-provider-gcp
    {{dyn}} build plugins/digitalocean --output build/dam-provider-do
    {{dyn}} build plugins/draw --output build/dam-provider-draw
    {{dyn}} build plugins/desk --output build/dam-provider-desk
    {{dyn}} build plugins/dial --output build/dam-provider-dial
    {{dyn}} build plugins/door --output build/dam-provider-door
    {{dyn}} build plugins/tf --output build/dam-provider-tf
    {{dyn}} build plugins/desk_operator --output build/dam-operator-bridge

# Build optimized release binaries
release:
    mkdir -p build
    {{dyn}} build . --release --output build/dam
    {{dyn}} build plugins/podman --release --output build/dam-provider-podman
    {{dyn}} build plugins/ssh --release --output build/dam-provider-ssh
    {{dyn}} build plugins/cloudflare --release --output build/dam-provider-cloudflare
    {{dyn}} build plugins/aws --release --output build/dam-provider-aws
    {{dyn}} build plugins/gcp --release --output build/dam-provider-gcp
    {{dyn}} build plugins/digitalocean --release --output build/dam-provider-do
    {{dyn}} build plugins/draw --release --output build/dam-provider-draw
    {{dyn}} build plugins/desk --release --output build/dam-provider-desk
    {{dyn}} build plugins/dial --release --output build/dam-provider-dial
    {{dyn}} build plugins/door --release --output build/dam-provider-door
    {{dyn}} build plugins/tf --release --output build/dam-provider-tf
    {{dyn}} build plugins/desk_operator --release --output build/dam-operator-bridge

# Install release binaries & DCF schemas for dcf lsp into ~/.local/bin and ~/.dam/schemas
install: release
    mkdir -p ~/.local/bin
    install -m 755 build/dam ~/.local/bin/dam
    install -m 755 build/dam-provider-podman ~/.local/bin/dam-provider-podman
    install -m 755 build/dam-provider-ssh ~/.local/bin/dam-provider-ssh
    install -m 755 build/dam-provider-cloudflare ~/.local/bin/dam-provider-cloudflare
    install -m 755 build/dam-provider-aws ~/.local/bin/dam-provider-aws
    install -m 755 build/dam-provider-gcp ~/.local/bin/dam-provider-gcp
    install -m 755 build/dam-provider-do ~/.local/bin/dam-provider-do
    install -m 755 build/dam-provider-draw ~/.local/bin/dam-provider-draw
    install -m 755 build/dam-provider-desk ~/.local/bin/dam-provider-desk
    install -m 755 build/dam-provider-dial ~/.local/bin/dam-provider-dial
    install -m 755 build/dam-provider-door ~/.local/bin/dam-provider-door
    install -m 755 build/dam-provider-tf ~/.local/bin/dam-provider-tf
    install -m 755 build/dam-operator-bridge ~/.local/bin/dam-operator-bridge
    ~/.local/bin/dam schemas

# Format all Dyn sources
fmt:
    {{dyn}} fmt main.dyn
    {{dyn}} fmt core
    {{dyn}} fmt cli
    {{dyn}} fmt plugins/podman
    {{dyn}} fmt plugins/ssh
    {{dyn}} fmt plugins/cloudflare
    {{dyn}} fmt plugins/aws
    {{dyn}} fmt plugins/gcp
    {{dyn}} fmt plugins/digitalocean
    {{dyn}} fmt plugins/draw
    {{dyn}} fmt plugins/desk
    {{dyn}} fmt plugins/dial
    {{dyn}} fmt plugins/door
    {{dyn}} fmt plugins/service_host
    {{dyn}} fmt plugins/desk_operator

# Build the static documentation site into build/site
site:
    mkdir -p build
    {{dyn}} build site --release --output build/dam-site
    ./build/dam-site . build/site

# The offline smoke suites (what CI runs): mocks only, no cloud account or network
smoke: build
    for suite in smoke smoke_engine smoke_state smoke_policy smoke_project smoke_modules smoke_providers smoke_aws smoke_digitalocean smoke_test_cmd smoke_api smoke_interrupt; do ./scripts/$suite.sh ./build/dam; done
    DAM_CONVERT_OFFLINE=1 ./scripts/smoke_convert.sh ./build/dam

# Run full verification suite (schemas, unit tests, build, the offline smoke suites + podman/desk integration)
verify: test smoke
    ./scripts/smoke_podman_and_desk.sh ./build/dam ./build/dam-provider-podman ../desk/build/desk

# End-to-end smoke of dial/desk/door/draw resources and tool versions (DAM_SMOKE_TOOLS=installed: offline)
smoke-tools: build
    ./scripts/smoke_tools.sh ./build/dam

# door connectors and TLS against a real door (DOOR_BIN=/path/to/door, 0.4.0+; 0.6.0+ for every section)
smoke-door: build
    ./scripts/smoke_door_connectors.sh ./build/dam

# PostgreSQL remote state (--pg-url, a percent-encoded password) against a throwaway postgres:16 podman container
smoke-pg: build
    ./scripts/smoke_pg.sh ./build/dam

# The Automation API clients (sdk/go, sdk/typescript, sdk/python) against build/dam, toolchains from mise
test-sdk: build
    ./scripts/test_sdks.sh ./build/dam

# The tf bridge (dam-provider-tf) with real registry providers (random, null, tls, local, time) run by OpenTofu
smoke-tf: build
    ./scripts/smoke_tf.sh ./build/dam

# dam convert and dam state import-tfstate: golden conversions, then a tofu round trip (needs tofu and the registry)
smoke-convert: build
    ./scripts/smoke_convert.sh ./build/dam

# Remote SSH/systemd smoke against a throwaway systemd+sshd podman container
smoke-ssh: build
    ./scripts/smoke_ssh.sh ./build/dam
