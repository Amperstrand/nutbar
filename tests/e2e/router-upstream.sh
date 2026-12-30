#!/bin/sh
# upstream — switch the MT3000's internet source without recompiling TollGate.
#
# Usage:
#   upstream wifi <ssid> <password>   Switch to a WiFi upstream
#   upstream usb                      Switch to USB tethering (phone via USB-A)
#   upstream status                   Show current upstream + internet state
#   upstream test <seconds> <ssid> <password>   Test switching cycle (wifi → usb → wifi)
#
# WiFi mode: configures wireless.tollgate_uplink (STA on radio0)
# USB mode: brings up usb0 with DHCP, disables WiFi STA, sets default route

set -e

WIFI_IFACE="wireless.tollgate_uplink"
STA_DEV="phy0-sta0"
USB_DEV="usb0"
USB_NET="usbwan"

status() {
    echo "=== upstream status ==="
    echo "WiFi STA: $(uci -q get ${WIFI_IFACE}.ssid || echo 'not set')"
    echo "STA link: $(iw dev ${STA_DEV} link 2>/dev/null | grep SSID || echo 'not connected')"
    echo "STA addr: $(ip -4 addr show ${STA_DEV} 2>/dev/null | grep -o 'inet [0-9./]*' || echo 'none')"
    echo "USB dev:  $(ip link show ${USB_DEV} 2>/dev/null | grep -o 'state [A-Z]*' || echo 'not present')"
    echo "USB addr: $(ip -4 addr show ${USB_DEV} 2>/dev/null | grep -o 'inet [0-9./]*' || echo 'none')"
    echo "Default:  $(ip route show default | head -1 || echo 'none')"
    echo "Internet: $(wget -T 8 -q -O /dev/null http://example.com && echo 'OK (200)' || echo 'FAIL')"
    echo "WWAN:     $(ubus call network.interface.wwan status 2>/dev/null | grep -o '"up": [a-z]*' | head -1)"
}

switch_wifi() {
    SSID="$1"
    PASSWORD="$2"
    echo "=== switching to WiFi: ${SSID} ==="

    # Disable USB upstream if active
    uci -q delete network.${USB_NET} 2>/dev/null
    uci commit network

    # Configure WiFi STA
    uci set ${WIFI_IFACE}.ssid="${SSID}"
    uci set ${WIFI_IFACE}.encryption='psk2'
    uci set ${WIFI_IFACE}.key="${PASSWORD}"
    uci -q delete ${WIFI_IFACE}.disabled 2>/dev/null
    uci commit wireless

    # Bring up WiFi
    wifi reload
    echo "Waiting for ${STA_DEV} to connect..."
    i=0
    while [ $i -lt 20 ]; do
        sleep 3
        SSID_NOW=$(iw dev ${STA_DEV} link 2>/dev/null | grep -o 'SSID: .*' | cut -d' ' -f2)
        if [ "$SSID_NOW" = "$SSID" ]; then
            echo "Connected to ${SSID} (${STA_DEV})"
            ubus call network.interface.wwan up 2>/dev/null
            sleep 5
            echo "Internet: $(wget -T 10 -q -O /dev/null http://example.com && echo 'OK (200)' || echo 'FAIL')"
            return 0
        fi
        i=$((i + 1))
    done
    echo "ERROR: could not connect to ${SSID}"
    return 1
}

switch_usb() {
    echo "=== switching to USB tethering ==="

    # Disable WiFi STA (bring it down but don't remove config)
    uci set ${WIFI_IFACE}.disabled='1'
    uci commit wireless
    wifi reload
    sleep 3

    # Check if USB device is present
    if ! ip link show ${USB_DEV} >/dev/null 2>&1; then
        echo "ERROR: ${USB_DEV} not found — is the phone plugged into the router's USB port?"
        echo "Enable USB tethering on the phone: Settings → Hotspot & Tethering → USB Tethering"
        return 1
    fi

    # Create/ensure usbwan network interface
    uci -q delete network.${USB_NET} 2>/dev/null
    uci set network.${USB_NET}=interface
    uci set network.${USB_NET}.proto='dhcp'
    uci set network.${USB_NET}.device="${USB_DEV}"
    uci -q add_list network.${USB_NET}.dns='1.1.1.1'
    uci -q add_list network.${USB_NET}.dns='1.0.0.1'
    uci commit network

    # Bring up the interface
    ip link set ${USB_DEV} up
    ubus call network reload 2>/dev/null
    sleep 5
    ubus call network.interface.${USB_NET} up 2>/dev/null
    sleep 8

    # Check we got an address
    USB_ADDR=$(ip -4 addr show ${USB_DEV} 2>/dev/null | grep -o 'inet [0-9./]*')
    if [ -z "$USB_ADDR" ]; then
        echo "ERROR: no IP on ${USB_DEV} — USB tethering may not be enabled on the phone"
        echo "Falling back to WiFi..."
        uci -q delete network.${USB_NET}
        uci set ${WIFI_IFACE}.disabled='0'
        uci commit
        wifi reload
        return 1
    fi
    echo "Got ${USB_ADDR}"

    # Set USB as default route (metric 10 = higher priority than wwan's 600)
    USB_GW=$(ip route show dev ${USB_DEV} | grep -o 'via [0-9.]*' | cut -d' ' -f2)
    if [ -n "$USB_GW" ]; then
        ip route replace default via ${USB_GW} dev ${USB_DEV} metric 10
        echo "Default route: via ${USB_GW} dev ${USB_DEV} (metric 10)"
    fi

    echo "Internet: $(wget -T 10 -q -O /dev/null http://example.com && echo 'OK (200)' || echo 'FAIL')"
}

test_cycle() {
    DELAY="${1:-30}"
    WIFI_SSID="${2:?usage: upstream test <seconds> <ssid> <password>}"
    WIFI_PASS="${3:?usage: upstream test <seconds> <ssid> <password>}"

    echo "=== upstream test: wifi ↔ usb every ${DELAY}s ==="

    echo "--- Phase 1: WiFi (${WIFI_SSID}) ---"
    switch_wifi "$WIFI_SSID" "$WIFI_PASS"
    status
    echo "Holding for ${DELAY}s..."
    sleep "$DELAY"

    echo ""
    echo "--- Phase 2: USB tethering ---"
    switch_usb
    status
    echo "Holding for ${DELAY}s..."
    sleep "$DELAY"

    echo ""
    echo "--- Phase 3: back to WiFi (${WIFI_SSID}) ---"
    switch_wifi "$WIFI_SSID" "$WIFI_PASS"
    status

    echo ""
    echo "=== test cycle complete ==="
}

case "${1:-}" in
    wifi)   shift; switch_wifi "$@" ;;
    usb)    switch_usb ;;
    status) status ;;
    test)   shift; test_cycle "$@" ;;
    *)      echo "Usage: $0 {wifi <ssid> <pass> | usb | status | test [delay] [ssid] [pass]}"; exit 1 ;;
esac
