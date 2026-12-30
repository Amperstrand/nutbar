#!/bin/bash
# upstream-test.sh — autonomous USB tethering test for the MT3000.
# Runs DETACHED from opencode (survives disconnection), writes evidence to disk.
#
# Tests the full WiFi ↔ USB upstream switching cycle:
#   1. Verify WiFi upstream works
#   2. Check if usb0 appeared after phone tethering toggle
#   3. If usb0: DHCP → verify internet via USB
#   4. If internet via USB: switch default route, verify
#   5. Switch back to WiFi, verify
#   6. Write RESULT.json + full log
#
# The script handles the case where the router crashes (TollGate SSID disappears)
# by detecting the loss and waiting for recovery.
#
# Usage: systemd-run --user --unit=upstream-test --collect bash upstream-test.sh

set -uo pipefail

TS="$(date +%Y%m%d-%H%M%S)"
DIR="$HOME/src/tollgate-demo/upstream-tests/$TS"
mkdir -p "$DIR"
LOG="$DIR/test.log"
RESULT="$DIR/RESULT.json"
SSH="ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -i $HOME/src/tollgate-demo/keys/harness_key root@192.168.1.1"
ROUTER_IP="192.168.1.1"

log() { printf '[%s] %s\n' "$(date +%T)" "$*" | tee -a "$LOG"; }

wait_for_router() {
    local timeout="${1:-120}"
    local waited=0
    log "waiting for router at $ROUTER_IP (timeout ${timeout}s)..."
    while [ $waited -lt "$timeout" ]; do
        if timeout 2 bash -c "echo > /dev/tcp/$ROUTER_IP/22" 2>/dev/null; then
            log "router reachable after ${waited}s"
            return 0
        fi
        sleep 5
        waited=$((waited + 5))
    done
    log "ERROR: router unreachable after ${timeout}s"
    return 1
}

router() {
    $SSH "$@" 2>/dev/null
}

echo '{' > "$RESULT"

log "=== upstream test start ==="
log "step 1: ensure we can reach the router"

# If we're on w3.hub, switch to TollGate first
CURRENT_SSID=$(curl -s --max-time 3 http://127.0.0.1:3939/wifi 2>/dev/null | jq -r '.active_ssid // empty')
log "current laptop SSID: $CURRENT_SSID"

if [ "$CURRENT_SSID" != "TollGate-326D" ]; then
    log "switching laptop to TollGate-326D..."
    curl -s -X POST -H 'Content-Type: application/json' \
        -d '{"ssid":"TollGate-326D"}' http://127.0.0.1:3939/wifi/connect >/dev/null 2>&1
    sleep 10
fi

# Check if we can reach the router
if ! timeout 2 bash -c "echo > /dev/tcp/$ROUTER_IP/22" 2>/dev/null; then
    log "router not reachable — waiting for it to come up..."
    if ! wait_for_router 120; then
        echo '  "outcome": "ROUTER-DOWN"' >> "$RESULT"
        echo '}' >> "$RESULT"
        log "FATAL: cannot reach router"
        exit 1
    fi
fi
echo '  "router_reachable": true,' >> "$RESULT"
log "router reachable"

# Step 2: Check router state
log "step 2: router state after reboot/USB event"
ROUTER_INFO=$(router '
echo "uptime: $(cut -d. -f1 /proc/uptime)s"
echo "wifi_ssid: $(iw dev phy0-sta0 link 2>/dev/null | grep -o "SSID: .*" | cut -d" " -f2)"
echo "internet: $(wget -T 8 -q -O /dev/null http://example.com && echo 200 || echo FAIL)"
echo "=== all interfaces:"
ls /sys/class/net/
echo "=== usb interfaces:"
for iface in $(ls /sys/class/net/); do
    drv=$(readlink /sys/class/net/$iface/device/driver 2>/dev/null | xargs basename 2>/dev/null)
    [ -n "$drv" ] && echo "$iface driver=$drv"
done
echo "=== dmesg USB:"
dmesg | grep -iE "usb|rndis|cdc" | tail -10
echo "=== ADB devices:"
adb devices 2>/dev/null
echo "=== phone USB state:"
cat /sys/bus/usb/devices/1-1/idVendor /sys/bus/usb/devices/1-1/idProduct 2>/dev/null
cat /sys/bus/usb/devices/1-1/product 2>/dev/null
')
echo "$ROUTER_INFO" >> "$LOG"
log "router info collected"

# Step 3: Check for usb0 or any new network interface from the phone
log "step 3: checking for USB network interface"
USB_IFACE=$(router 'ls /sys/class/net/ | while read i; do
    drv=$(readlink /sys/class/net/$i/device/driver 2>/dev/null | xargs basename 2>/dev/null)
    case "$drv" in rndis_host|cdc_ether|usbnet) echo "$i"; exit 0;; esac
done')

if [ -n "$USB_IFACE" ]; then
    log "USB interface found: $USB_IFACE"
    echo "  \"usb_interface\": \"$USB_IFACE\"," >> "$RESULT"

    # Step 4: Bring it up and get DHCP
    log "step 4: bringing up $USB_IFACE with DHCP"
    router "ip link set $USB_IFACE up; udhcpc -i $USB_IFACE -n -q -t 10 2>&1 | tail -3"
    USB_ADDR=$(router "ip -4 addr show $USB_IFACE 2>/dev/null | grep -o 'inet [0-9./]*'")
    log "USB address: $USB_ADDR"
    echo "  \"usb_addr\": \"$USB_ADDR\"," >> "$RESULT"

    if [ -n "$USB_ADDR" ]; then
        # Step 5: Test internet via USB (source-bound)
        log "step 5: testing internet via USB"
        USB_PING=$(router "ping -c 3 -W 5 -I $USB_IFACE 8.8.8.8 2>/dev/null | tail -1")
        log "USB ping: $USB_PING"
        USB_OK=$(echo "$USB_PING" | grep -c "0% loss")
        echo "  \"usb_ping_ok\": $([ $USB_OK -gt 0 ] && echo true || echo false)," >> "$RESULT"

        if [ $USB_OK -gt 0 ]; then
            log "internet works via USB — attempting route switch"

            # Step 6: Switch default route to USB
            log "step 6: switching default route to USB"
            USB_GW=$(router "ip route show dev $USB_IFACE | grep -o 'via [0-9.]*' | cut -d' ' -f2")
            log "USB gateway: $USB_GW"

            if [ -n "$USB_GW" ]; then
                router "ip route replace default via $USB_GW dev $USB_IFACE metric 10"
                sleep 3
                NEW_INET=$(router 'wget -T 8 -q -O /dev/null http://example.com && echo 200 || echo FAIL')
                log "internet after route switch: $NEW_INET"
                echo "  \"internet_via_usb\": \"$NEW_INET\"," >> "$RESULT"

                # Step 7: Switch back to WiFi
                log "step 7: switching back to WiFi"
                router "ip route del default via $USB_GW dev $USB_IFACE metric 10 2>/dev/null"
                sleep 3
                WIFI_INET=$(router 'wget -T 8 -q -O /dev/null http://example.com && echo 200 || echo FAIL')
                log "internet back on WiFi: $WIFI_INET"
                echo "  \"internet_via_wifi\": \"$WIFI_INET\"," >> "$RESULT"

                if [ "$NEW_INET" = "200" ] && [ "$WIFI_INET" = "200" ]; then
                    echo '  "outcome": "PASS-BOTH"' >> "$RESULT"
                    log "=== PASS: both USB and WiFi upstreams verified ==="
                elif [ "$NEW_INET" = "200" ]; then
                    echo '  "outcome": "PASS-USB-ONLY"' >> "$RESULT"
                    log "=== PARTIAL: USB works, WiFi fallback failed ==="
                else
                    echo '  "outcome": "FAIL-USB-ROUTE"' >> "$RESULT"
                    log "=== FAIL: USB route didn'\''t provide internet ==="
                fi
            else
                echo '  "outcome": "FAIL-NO-GATEWAY"' >> "$RESULT"
                log "no gateway on USB interface"
            fi
        else
            echo '  "outcome": "FAIL-USB-NO-INTERNET"' >> "$RESULT"
            log "USB interface has IP but no internet"
        fi
    else
        echo '  "outcome": "FAIL-NO-DHCP"' >> "$RESULT"
        log "USB interface exists but no DHCP address"
    fi
else
    log "no USB network interface found"
    echo '  "usb_interface": null,' >> "$RESULT"

    # Check if the phone is detected at all
    PHONE=$(router 'adb devices 2>/dev/null | grep -v "List\|^$" | head -1')
    if [ -n "$PHONE" ]; then
        log "phone detected via ADB: $PHONE"
        echo "  \"phone_detected\": true," >> "$RESULT"

        # Try enabling tethering from the router
        log "attempting to enable USB tethering via ADB..."
        router 'adb shell svc usb setFunctions rndis 2>&1' >> "$LOG"
        sleep 5

        # Check again for USB interface
        USB_IFACE=$(router 'ls /sys/class/net/ | while read i; do
            drv=$(readlink /sys/class/net/$i/device/driver 2>/dev/null | xargs basename 2>/dev/null)
            case "$drv" in rndis_host|cdc_ether|usbnet) echo "$i"; exit 0;; esac
        done')

        if [ -n "$USB_IFACE" ]; then
            log "USB interface appeared after svc command: $USB_IFACE"
            echo "  \"usb_interface_after_svc\": \"$USB_IFACE\"," >> "$RESULT"
            echo '  "outcome": "SVC-WORKED"' >> "$RESULT"
        else
            log "svc command did not create USB interface"
            echo '  "outcome": "NEEDS-MANUAL-TOGGLE"' >> "$RESULT"
            log "NOTE: user must manually toggle USB tethering on the phone"
            log "The settings screen can be opened via: adb shell am start -a android.settings.TETHER_SETTINGS"
        fi
    else
        log "no phone detected — is it plugged in?"
        echo '  "phone_detected": false,' >> "$RESULT"
        echo '  "outcome": "NO-PHONE"' >> "$RESULT"
    fi
fi

# Restore laptop to w3.hub (so opencode regains internet)
log "restoring laptop to w3.hub..."
curl -s -X POST -H 'Content-Type: application/json' \
    -d '{"profile":"w3.hub Guests"}' http://127.0.0.1:3939/wifi/fallback >/dev/null 2>&1
nmcli con up "w3.hub Guests" >/dev/null 2>&1
sleep 5

echo "  \"ended\": \"$(date +%T)\"" >> "$RESULT"
echo "}" >> "$RESULT"
log "=== upstream test complete ==="
log "results: $RESULT"
log "log: $LOG"
