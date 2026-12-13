# Host-side checks (these run without Xcode; the iOS build needs Xcode —
# see README.md).

.PHONY: test clippy ios-device ios-sim open

test:
	cd rust-core && cargo test --release

clippy:
	cd rust-core && cargo clippy --release --all-targets

# Full iOS builds. Require Xcode (iOS SDKs) to be installed.
ios-device:
	scripts/build-rust-target.sh aarch64-apple-ios

ios-sim:
	scripts/build-rust-target.sh aarch64-apple-ios-sim

open:
	open PDFReader.xcodeproj
