#!/bin/sh
# Builds one target of the fixture's Xcode project (Hello or HelloGallery) into App/build/<target>.app,
# making the project with XcodeGen first when prepare has not.
#
#   sh App/build.sh <Hello|HelloGallery>
set -eu
cd "$(dirname "$0")"
[ -d Hello.xcodeproj ] || xcodegen generate --spec project.yml --quiet
xcodebuild -project Hello.xcodeproj -target "$1" -configuration Debug CONFIGURATION_BUILD_DIR="$PWD/build" build -quiet
test -d "build/$1.app"
