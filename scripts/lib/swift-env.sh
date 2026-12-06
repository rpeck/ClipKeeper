# Sourced by the build scripts. Sets SWIFT_BUILD_FLAGS for `swift build` and `swift test`.
#
# Some Command Line Tools installs ship an empty C++ header folder in the
# toolchain (only __cxx_version), and the C++ standard library headers live
# only in the SDK. BoringSSL, inside swift-nio-ssl, is C++, so point its
# compiles at the SDK headers in that case.
#
# Add the flag only when the compiler cannot find <memory> by itself. Xcode
# finds it, and the flag would then mix the headers of two SDKs: with Xcode
# selected, `xcrun --show-sdk-path` can still return the Command Line Tools
# SDK, and the macOS 26.2 SDK does not compile with those headers.
SWIFT_BUILD_FLAGS=()
if ! echo '#include <memory>' | xcrun clang++ -x c++ -fsyntax-only - >/dev/null 2>&1; then
  _ck_sdk="$(xcrun --show-sdk-path 2>/dev/null || true)"
  if [[ -n "$_ck_sdk" && -f "$_ck_sdk/usr/include/c++/v1/memory" ]]; then
    SWIFT_BUILD_FLAGS=(-Xcxx -isystem -Xcxx "$_ck_sdk/usr/include/c++/v1")
  fi
  unset _ck_sdk
fi
