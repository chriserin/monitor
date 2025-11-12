#!/bin/bash

set -e

# If executable exists, remove it
if [ -f ./monitor ]; then
  echo "Removing existing executable..."
  rm ./monitor
fi

echo "Compiling Swift audio bridge..."
cd audio
swiftc -c -parse-as-library AudioBridge.swift -o AudioBridge.o \
  -target arm64-apple-macos13
cd ..

echo "Building Go project..."
go build -o monitor

echo "Build complete!"
