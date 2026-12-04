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
    {{dcf}} schema schemas/resource.schema.dcf
    {{dcf}} schema schemas/stack.schema.dcf
    {{dcf}} check examples/local_stack.dcf
    {{dcf}} check examples/prod_stack.dcf

# Typecheck all Dyn packages
check:
    {{dyn}} check .

# Run Dyn unit tests
test: schemas
    {{dyn}} test core

# Build the dam binary and pure-Dyn podman provider plugin
build:
    mkdir -p build
    {{dyn}} build . --output build/dam
    {{dyn}} build plugins/podman --output build/dam-provider-podman

# Build optimized release binaries
release:
    mkdir -p build
    {{dyn}} build . --release --output build/dam
    {{dyn}} build plugins/podman --release --output build/dam-provider-podman

# Format all Dyn sources
fmt:
    {{dyn}} fmt main.dyn core cli plugins/podman

# Run full verification suite (schemas, unit tests, build, live smoke + podman/desk integration)
verify: test build
    ./scripts/smoke.sh ./build/dam
    ./scripts/smoke_podman_and_desk.sh ./build/dam ./build/dam-provider-podman ../desk/build/desk
