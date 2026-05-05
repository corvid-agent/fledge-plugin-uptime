#!/bin/bash
set -e
swift build -c release
mkdir -p bin
cp .build/release/fledge-plugin-uptime bin/fledge-plugin-uptime
echo "Built bin/fledge-plugin-uptime"
