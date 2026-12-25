#!/bin/sh
# Register the Nikki apk feed in the image. The matching public key is
# installed at /etc/apk/keys/nikki.pem. Append instead of replacing any
# existing customfeeds.list entries.

FEED_URL="https://nikkinikki.pages.dev/openwrt-25.12/x86_64/nikki/packages.adb"
FEED_FILE="/etc/apk/repositories.d/customfeeds.list"

mkdir -p /etc/apk/repositories.d
touch "$FEED_FILE"
if ! grep -qxF "$FEED_URL" "$FEED_FILE"; then
    echo "$FEED_URL" >> "$FEED_FILE"
fi

exit 0
