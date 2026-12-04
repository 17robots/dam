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

# Build the dam binary
build:
    mkdir -p build
    {{dyn}} build . --output build/dam

# Build optimized release binary
release:
    mkdir -p build
    {{dyn}} build . --release --output build/dam

# Format all Dyn sources
fmt:
    {{dyn}} fmt main.dyn core cli

# Run full verification suite (schemas, unit tests, build, live smoke test)
verify: test build
    ./scripts/smoke.sh ./build/dam
