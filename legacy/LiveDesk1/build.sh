#!/bin/zsh
# Build LiveDesk.app and install it in ~/Applications.
set -e
cd "$(dirname "$0")"
APP=build/LiveDesk.app
rm -rf build && mkdir -p $APP/Contents/MacOS
xcrun swiftc -O -o $APP/Contents/MacOS/LiveDesk main.swift
cp Info.plist $APP/Contents/Info.plist
codesign --force --sign - $APP
mkdir -p ~/Applications
rm -rf ~/Applications/LiveDesk.app
cp -R $APP ~/Applications/LiveDesk.app
echo "Installed ~/Applications/LiveDesk.app"
