#!/bin/bash
# Double-clickable: disarm (Touch ID) and keep the window open to read the result.
cd "$(dirname "$0")"
./disarm
echo ""
echo "Done. Press Enter to close this window."
read
