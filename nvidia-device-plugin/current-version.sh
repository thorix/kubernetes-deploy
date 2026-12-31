#!/bin/sh
# Check for latest NVIDIA device plugin helm chart version

CURRENT_VERSION=$(grep -A 1 'name: nvidia-device-plugin$' Chart.yaml | grep 'version:' | sed 's/.*version: //')
LATEST_VERSION=$(curl -s https://api.github.com/repos/NVIDIA/k8s-device-plugin/releases/latest | grep '"tag_name":' | sed -E 's/.*"v([^"]+)".*/\1/')

echo "Current NVIDIA device plugin chart version: $CURRENT_VERSION"
echo "Latest NVIDIA device plugin chart version:  $LATEST_VERSION"

if [ "$CURRENT_VERSION" != "$LATEST_VERSION" ]; then
    echo ""
    echo "Update available!"
    echo "To update, run:"
    echo "  sed -i 's/version: $CURRENT_VERSION/version: $LATEST_VERSION/' Chart.yaml"
    echo "  sed -i 's/appVersion: \".*\"/appVersion: \"$LATEST_VERSION\"/' Chart.yaml"
    echo "  helm dependency update"
fi
