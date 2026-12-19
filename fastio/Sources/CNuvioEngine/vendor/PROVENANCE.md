# Nuvio Engine · macOS

The binary and its C ABI headers are from the [official 0.1.6 release](https://github.com/NuvioMedia/nuvio-engine/releases/tag/v0.1.6). The matching source revision is [167f8541d2e07212a9cf7034b9ca4a0c3b6be4d3](https://github.com/NuvioMedia/nuvio-engine/tree/167f8541d2e07212a9cf7034b9ca4a0c3b6be4d3). The release archive is `nuvio-engine-macos-universal-0.1.6.zip`, SHA-256 `6cecb4de12b128cec492e86cb9fa92df20faaacd4c486b84af029153987845b1`.

Extract the shipped dylib from `lib/`, the two C headers from `include/nuvio_engine/`, `BUILD-INFO.txt`, and the complete `licenses/` directory. The dylib's unsigned-input SHA-256 is `ef78d789f6d6dc5c8800c928226598c07e27ce6578c46e3ed739d731703cb887`. This matches Nuvio Desktop ba5fa773's release binary byte-for-byte. The arm64 and x86_64 slices depend only on macOS frameworks and system libraries. The release script checks the dylib hash before signing and copies notices to the app's Resources. Signing changes Mach-O bytes.

The engine is GPL-3.0-or-later; the upstream source and build recipe above include the pinned libtorrent and TLS backend changes. Preserve the engine notices and arrange corresponding source for redistribution as required by its license. The checked-in C adapter loads API version 3 and build 0.1.6 only; it imports function signatures from upstream's public header.
