export RUST_BACKTRACE := "1"
export BB_CACHE_LAYERS := "true"
export TEST_SECRET := "test123"
export BB_SKIP_VALIDATION := "true"
export BB_BUILD_DIGESTFILE := `echo "$(mktemp -d)/digest"`

set dotenv-load := true
set positional-arguments := true
set lazy

# default recipe to display help information
default:
  @just --list

# Clean up development files and images
clean: clean_container_build_scripts
  cargo clean
  command -v docker \
    && docker buildx --builder bluebuild prune -f \
    && docker system prune -f \
    || true
  command -v podman \
    && podman system prune -f \
    || true
  command -v earth \
    && earth prune --reset \
    || true

# Cleans build scripts generated from container testing which can be root
clean_container_build_scripts:
  sudo rm -fr integration-tests/test-repo/.bluebuild-scripts_*

# Install bluebuild using cargo with release optimization
install:
  cargo install --path . --locked

# Install bluebuild with all features with release optimizations
install-all-features:
  cargo install --all-features --path . --locked

# Install bluebuild using cargo with debug targets
install-debug:
  cargo install --debug --path . --locked

# Install bluebuild with all features and debug target
install-debug-all-features:
  cargo install --debug --all-features --path . --locked

# Run unit tests
test:
  cargo test --workspace -- --show-output

# Run unit tests for all features
test-all-features:
  cargo test --workspace --all-features -- --show-output

# Run clippy
lint:
  cargo clippy

# Run clippy for all features
lint-all-features:
  cargo clippy --all-features

# Watch the files and run cargo check on changes
watch:
  cargo watch -c

# Install bluebuild whenever there is a change in the project files
watch-install:
  cargo watch -c -x 'install --debug --locked --path .'

# Install bluebuild whenever there is a change in the project files
watch-install-all-features:
  cargo watch -c -x 'install --debug --locked --all-features --path .'

# Run tests anytime a file is changed
watch-test:
  cargo watch -c -x 'test --workspace -- --show-output'

# Run all feature tests anytime a file is changed
watch-test-all-features:
  cargo watch -c -x 'test --workspace --all-features -- --show-output'

# Run lint anytime a file is changed
watch-lint:
  cargo watch -c -x 'clippy'

# Run all feature lint anytime a file is changed
watch-lint-all-features:
  cargo watch -c -x 'clippy --all-features'

# Build the images
image-build:
  earth --platform native --ci -P +build-images

# Build the images and store locally
image-build-output:
  earth --output --platform native --ci -P +build-images

image-prebuild:
  earth --ci +prebuild

image-prebuild-publish:
  earth --ci --push +prebuild

image-publish: && image-digest
  earth \
    --push --ci -P +build-images-all \
    --RELEASE="true"

image-sign-publish: && image-digest
  earth \
    --secret COSIGN_PRIVATE_KEY \
    {{ cosign_password_secret }} \
    --secret GH_ACTOR \
    --secret GH_TOKEN \
    --push --ci -P +build-images-all \
    --SIGN="true" \
    --RELEASE="true"

tagged-image-sign-publish: && (image-digest "--TAGGED=true")
  earth \
    --secret COSIGN_PRIVATE_KEY \
    {{ cosign_password_secret }} \
    --secret GH_ACTOR \
    --secret GH_TOKEN \
    --push --ci -P +build-images-all \
    --SIGN="true" \
    --RELEASE="true" \
    --TAGGED="true"

latest-tagged-image-sign-publish: && (image-digest "--TAGGED=true" "--LATEST=true")
  earth \
    --secret COSIGN_PRIVATE_KEY \
    {{ cosign_password_secret }} \
    --secret GH_ACTOR \
    --secret GH_TOKEN \
    --push --ci -P +build-images-all \
    --SIGN="true" \
    --RELEASE="true" \
    --TAGGED="true" \
    --LATEST="true"

image-digest *args:
  earth +local-digest-list {{ args }}

# Expand the macros of a module for debugging
expand *args:
  cargo expand $@ > ./expand.rs
  $EDITOR ./expand.rs

# Installs cargo tools that help with development
tools:
  rustup toolchain install stable
  rustup override set stable
  rustup component add --toolchain stable rust-analyzer clippy rustfmt
  cargo install --locked cargo-watch cargo-expand bacon

# Run cargo release and push the tag separately
release *args:
  #!/usr/bin/env bash
  set -euxo pipefail

  rel_typ="$1"

  git pull
  earth --ci +run-checks

  # --workspace: updating all crates in the workspace
  # --no-tag: do not push tag for each new version
  # --no-confirm: don't look for user input, just run the command
  # --execute: not a dry run
  cargo release "$rel_typ" -v \
    --workspace \
    --no-tag \
    --no-confirm \
    --execute

  VERSION=$(cargo metadata --format-version 1 | jq -r '.packages[] | select(.name == "blue-build") .version')
  echo "Pushing tag: v${VERSION}"
  git tag -m "v${VERSION}" "v${VERSION}"
  git push origin "v${VERSION}"

  if [ "$rel_typ" = "rc" ] || [ "$rel_typ" = "beta" ] || [ "$rel_typ" = "alpha" ]; then
    gh release create --generate-notes --prerelease "v${VERSION}"
  else
    gh release create --generate-notes --latest "v${VERSION}"
  fi

should_push := if env('GITHUB_ACTIONS', '') != '' {
  if env('GH_TOKEN', '') != '' {
    '--push'
  } else {
    ''
  }
} else {
  ''
}

should_not_sign := if env('COSIGN_PRIVATE_KEY', '') == '' {
  '--no-sign'
} else {
  ''
}

cosign_password_secret := if env('COSIGN_PASSWORD', '') != '' {
  '--secret COSIGN_PASSWORD'
} else {
  '--secret COSIGN_PASSWORD='
}

project_path := `git remote get-url origin \
                  | sed -E 's|^[^:/]+://[^/]*/||; s|^.*:||; s/\.git$//' \
                  | tr '[:upper:]' '[:lower:]'`

cargo_bin := if env('CARGO_HOME', '') != '' {
  x"${CARGO_HOME:-}/bin/bluebuild"
} else {
  x"$HOME/.cargo/bin/bluebuild"
}

export BB_TEST_IMAGE_NAME := file_stem(project_path)

generate-test-secret:
  mkdir -p integration-tests/test-repo/secrets
  echo "321tset" > integration-tests/test-repo/secrets/test-secret

_output_digests:
  [ "{{ should_push }}" = "true" ] \
    && cat "$BB_BUILD_DIGESTFILE" \
    || echo "No digest file"

# Update the test schema files from the schemas listed on the BlueBuild schema site, optionally passing a different schema URL, such as a preview deployment
update-test-schemas schema_url="https://schema.blue-build.org":
  #!/usr/bin/env bash
  set -euo pipefail

  base_url="{{schema_url}}"
  base_url="${base_url%/}"

  # The schema site index page links every schema file it serves
  curl --fail --silent --show-error --location "${base_url}/" \
    | grep -o 'href="[^"]*\.json"' \
    | sed 's/href="//; s/"$//; s|^/||' \
    | while IFS= read -r rel; do
        echo "Updating ${rel}"
        file="test-files/schema/${rel}"
        tmp="${file}.tmp"
        mkdir -p "$(dirname "${file}")"
        # The site answers missing files with an HTML page and a 200 status,
        # so validate the download before replacing the test file
        if ! curl --fail --silent --show-error --location \
          --output "${tmp}" "${base_url}/${rel}" \
          || ! jq empty "${tmp}"; then
          rm -f "${tmp}"
          echo "Failed updating ${rel} from ${base_url}/${rel}" >&2
          exit 1
        fi
        mv "${tmp}" "${file}"
      done

# Run all integration tests
integration-tests: generate-test-secret test-docker-build test-empty-files-build test-arm64-build test-podman-build test-buildah-build test-generate-iso-image test-generate-iso-recipe test-multiplatform

# Run docker driver integration test
test-docker-build: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    --retry-push \
    -B docker \
    -S sigstore \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    recipes/recipe.yml recipes/recipe-gts.yml

test-recipe-v2-build: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    --retry-push \
    -S sigstore \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    recipes/recipe-v2.yml

test-empty-files-build: generate-test-secret install-debug-all-features
  cd integration-tests/empty-files-repo \
  && {{ cargo_bin }} build \
    --retry-push \
    -B docker \
    -S sigstore \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv

test-env-expansion-build: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && DESC_EXT="Test description" \
  VERSION="43" \
  {{ cargo_bin }} build \
    --retry-push \
    -B docker \
    -S sigstore \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    recipes/recipe-env-expansion.yml

test-bluefin-build: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    --retry-push \
    -B docker \
    -S sigstore \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    recipes/recipe-bluefin.yml

test-chunkah-build: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    --chunkah \
    recipes/recipe-chunkah.yml

test-build-chunked-oci-build: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    --build-chunked-oci \
    recipes/recipe-build-chunked-oci.yml

test-rechunk-build: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    --rechunk \
    recipes/recipe-rechunk.yml

test-fresh-rechunk-build: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    --rechunk \
    --rechunk-clear-plan \
    recipes/recipe-rechunk.yml

# Run arm integration test
test-arm64-build: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    --retry-push \
    --platform linux/arm64 \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    recipes/recipe-arm64.yml

# Run docker driver external login integration test
test-docker-build-external-login: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    --retry-push \
    -S sigstore \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    recipes/recipe-docker-external.yml

# Run podman driver integration test
test-podman-build: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    --retry-push \
    -B podman \
    -S sigstore \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    recipes/recipe-podman.yml

# Run buildah driver integration test
test-buildah-build: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    --retry-push \
    -B buildah \
    -S sigstore \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    recipes/recipe-buildah.yml

# Run the multi-platform builds
test-multiplatform: test-multiplatform-docker test-multiplatform-podman test-multiplatform-buildah test-multiplatform-chunkah test-multiplatform-build-chunked-oci test-multiplatform-rechunk

test-multiplatform-docker: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    --retry-push \
    -B docker \
    -S sigstore \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    recipes/recipe-multiplatform-docker.yml

test-multiplatform-podman: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    --retry-push \
    -B podman \
    -S sigstore \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    recipes/recipe-multiplatform-podman.yml

test-multiplatform-buildah: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    --retry-push \
    -B buildah \
    -S sigstore \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    recipes/recipe-multiplatform-buildah.yml

test-multiplatform-chunkah: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    --retry-push \
    --chunkah \
    --remove-base-image \
    -S sigstore \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    recipes/recipe-multiplatform-chunkah.yml

test-multiplatform-build-chunked-oci: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    --retry-push \
    --build-chunked-oci \
    --remove-base-image \
    -S sigstore \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    recipes/recipe-multiplatform-build-chunked-oci.yml

test-multiplatform-rechunk: generate-test-secret install-debug-all-features && _output_digests
  cd integration-tests/test-repo \
  && {{ cargo_bin }} build \
    --retry-push \
    --rechunk \
    -S sigstore \
    {{ should_push }} \
    {{ should_not_sign }} \
    -vv \
    recipes/recipe-multiplatform-rechunk.yml

# Run ISO generator for images
test-generate-iso-image: generate-test-secret install-debug-all-features
  #!/usr/bin/env bash
  set -eu
  ISO_OUT=$(mktemp -d)
  {{ cargo_bin }} generate-iso -vv --output-dir "$ISO_OUT" image ghcr.io/{{ project_path }}/test:latest

# Run ISO generator for images using web-ui
test-generate-iso-web-ui: generate-test-secret install-debug-all-features
  #!/usr/bin/env bash
  set -eu
  ISO_OUT=$(mktemp -d)
  {{ cargo_bin }} generate-iso -vv --output-dir "$ISO_OUT" --web-ui image ghcr.io/{{ project_path }}/test:latest

# Run ISO generator for images
test-generate-iso-recipe: generate-test-secret install-debug-all-features
  #!/usr/bin/env bash
  set -eu
  ISO_OUT=$(mktemp -d)
  cd integration-tests/test-repo
  {{ cargo_bin }} generate-iso -vv --output-dir "$ISO_OUT" recipe recipes/recipe.yml

# Build a local cli image
build-local-cli-image:
  earth --ci --output -P +blue-build-cli

git_sha := `git rev-parse HEAD`
tty_arg := `[ -t 0 ] && echo "t" || echo ""`

# Run a command in the cli container
exec-cli-container +args: build-local-cli-image
  docker run -i{{ tty_arg }} --privileged --rm \
    -v ./integration-tests/test-repo:/bluebuild \
    -v bluebuild-containers:/var/lib/containers/ \
    -e TEST_SECRET="$TEST_SECRET" \
    ghcr.io/{{ project_path }}:{{ git_sha }} \
    {{ args }}

# Run a cli container using the podman build driver
test-container-podman-build: \
  generate-test-secret \
  (exec-cli-container "bluebuild" "build" "-B" "podman" "-vv")

# Run a cli container using the podman build driver with chunkah
test-container-podman-chunkah: \
  generate-test-secret \
  (exec-cli-container "bluebuild" "build" "-B" \
    "podman" "-vv" "--chunkah" "--squash" "recipes/recipe-chunkah.yml")

# Run a cli container using the podman build driver with build-chunked-oci
test-container-podman-build-chunked-oci: \
  generate-test-secret \
  (exec-cli-container "bluebuild" "build" "-B" \
    "podman" "-vv" "--build-chunked-oci" "recipes/recipe-build-chunked-oci.yml")

# Run a cli container using the podman build driver with rechunk
test-container-podman-rechunk: \
  generate-test-secret \
  (exec-cli-container "bluebuild" "build" "-B" \
    "podman" "-vv" "--rechunk" "recipes/recipe-rechunk.yml")
