#!/bin/sh
set -eu
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
export RUSTUP_TOOLCHAIN="${RUSTUP_TOOLCHAIN:-1.91.1}"
export CARGO_TARGET_DIR="${PROJECT_TEMP_DIR}/security-rust"
mkdir -p "$BUILT_PRODUCTS_DIR/security"
set --
for architecture in ${ARCHS:?}; do
  case "${PLATFORM_NAME:?}/$architecture" in
    iphoneos/arm64) triple=aarch64-apple-ios ;;
    iphonesimulator/arm64) triple=aarch64-apple-ios-sim ;;
    iphonesimulator/x86_64) triple=x86_64-apple-ios ;;
    *) echo "Unsupported security library target: $PLATFORM_NAME/$architecture" >&2; exit 2 ;;
  esac
  cargo build --manifest-path "$SRCROOT/../security/Cargo.toml" --locked --release --target "$triple"
  set -- "$@" "$CARGO_TARGET_DIR/$triple/release/libmechmote_security.a"
done
if [ "$#" -eq 1 ]; then
  cp "$1" "$BUILT_PRODUCTS_DIR/security/libmechmote_security.a"
else
  xcrun lipo -create "$@" -output "$BUILT_PRODUCTS_DIR/security/libmechmote_security.a"
fi
if [ "$CONFIGURATION" = Debug ]; then
  destination="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
  mkdir -p "$destination"
  rm -f "$destination/MechMote-Sense-0.3.0-dev1.uf2" "$destination/MechMote-Sense-0.3.0-dev2.uf2" "$destination/MechMote-Sense-0.3.0-dev3.uf2"
  cp "$SRCROOT/../firmware/tests/images/MechMote-Sense-0.3.0-dev4.uf2" "$destination/"
fi
