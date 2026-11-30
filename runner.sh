#!/bin/bash
set -euo pipefail

wda_pid=''
proxy_pid=''
tunnel_pid=''
announced=0
cleanup() {
  result=$?
  trap - EXIT INT TERM
  for pid in "$tunnel_pid" "$proxy_pid" "$wda_pid"; do
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
  done
  if [ "$announced" = 1 ]; then
    state=error
    [ "$result" -eq 0 ] && state=success
    gh api -X POST "repos/$GITHUB_REPOSITORY/statuses/$GITHUB_SHA" \
      -f state="$state" -f context='midscene-wda-tunnel' \
      -f description='Isolated simulator tunnel stopped' >/dev/null || true
  fi
  exit "$result"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

test -n "${WDA_PROXY_TOKEN:-}"
test -n "${GH_TOKEN:-}"
cd "$RUNNER_TEMP"
export DEVELOPER_DIR=/Applications/Xcode_16.4.app/Contents/Developer
export WDA_STOP_FILE="$RUNNER_TEMP/midscene-stop"

device_id="$(xcrun simctl list devices available --json | node -e '
  let input = "";
  process.stdin.on("data", chunk => input += chunk);
  process.stdin.on("end", () => {
    const devices = JSON.parse(input).devices;
    const runtime = Object.keys(devices).find(key => key.endsWith("iOS-18-5"));
    const device = runtime && devices[runtime].find(item => item.name === "iPhone 16");
    if (!device) process.exit(1);
    process.stdout.write(device.udid);
  });
')"
xcrun simctl boot "$device_id"
xcrun simctl bootstatus "$device_id" -b
echo 'Isolated iPhone simulator booted.'

env -u WDA_PROXY_TOKEN -u GH_TOKEN \
  TEST_RUNNER_USE_IP=127.0.0.1 TEST_RUNNER_USE_PORT=8100 \
  xcodebuild build-for-testing test-without-building \
    -project "$RUNNER_TEMP/package/WebDriverAgent.xcodeproj" \
    -scheme WebDriverAgentRunner -destination "platform=iOS Simulator,id=$device_id" \
    CODE_SIGNING_ALLOWED=NO USE_IP=127.0.0.1 USE_PORT=8100 MJPEG_SERVER_PORT=9100 \
    >"$RUNNER_TEMP/wda.log" 2>&1 &
wda_pid=$!

wda_ready=0
for ((i=0; i<180; i++)); do
  if curl -fsS --connect-timeout 2 http://127.0.0.1:8100/status >/dev/null 2>&1; then
    wda_ready=1
    break
  fi
  if ! kill -0 "$wda_pid" 2>/dev/null; then break; fi
  sleep 3
done
if [ "$wda_ready" != 1 ]; then
  echo 'WebDriverAgent did not start.'
  tail -n 60 "$RUNNER_TEMP/wda.log" || true
  exit 1
fi

for port in 8100 9100; do
  bindings="$(lsof -nP -iTCP:"$port" -sTCP:LISTEN -F n 2>/dev/null | grep '^n' || true)"
  if [ "$port" = 8100 ] && [ "$bindings" != 'n127.0.0.1:8100' ]; then
    echo 'Refusing to expose a WDA control server not bound exclusively to loopback.'
    exit 1
  fi
  if [ "$port" = 9100 ] && [ -n "$bindings" ] && [ "$bindings" != 'n127.0.0.1:9100' ]; then
    echo 'Refusing to expose an MJPEG server not bound exclusively to loopback.'
    exit 1
  fi
done
echo 'WDA listeners are restricted to loopback.'

env -u GH_TOKEN node "$RUNNER_TEMP/remote-proxy.cjs" >"$RUNNER_TEMP/proxy.log" 2>&1 &
proxy_pid=$!
proxy_ready=0
for ((i=0; i<20; i++)); do
  code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 http://127.0.0.1:18100/status || true)"
  if [ "$code" = 401 ]; then proxy_ready=1; break; fi
  if ! kill -0 "$proxy_pid" 2>/dev/null; then break; fi
  sleep 1
done
if [ "$proxy_ready" != 1 ]; then
  echo 'Authenticated proxy did not reject an unauthenticated request.'
  exit 1
fi

env -u WDA_PROXY_TOKEN -u GH_TOKEN "$RUNNER_TEMP/cloudflared" tunnel \
  --no-autoupdate --protocol http2 --url http://127.0.0.1:18100 \
  >"$RUNNER_TEMP/cloudflared.log" 2>&1 &
tunnel_pid=$!
tunnel_url=''
for ((i=0; i<90; i++)); do
  tunnel_url="$(grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' "$RUNNER_TEMP/cloudflared.log" | head -n 1 || true)"
  [ -n "$tunnel_url" ] && break
  if ! kill -0 "$tunnel_pid" 2>/dev/null; then break; fi
  sleep 1
done
if [ -z "$tunnel_url" ]; then
  echo 'The temporary tunnel did not start.'
  tail -n 30 "$RUNNER_TEMP/cloudflared.log" || true
  exit 1
fi

external_rejected=0
for ((i=0; i<45; i++)); do
  code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 "$tunnel_url/status" || true)"
  if [ "$code" = 401 ]; then external_rejected=1; break; fi
  sleep 2
done
if [ "$external_rejected" != 1 ]; then
  echo 'The public tunnel did not confirm unauthenticated access is rejected.'
  exit 1
fi

gh api -X POST "repos/$GITHUB_REPOSITORY/statuses/$GITHUB_SHA" \
  -f state=pending -f context='midscene-wda-tunnel' \
  -f target_url="$tunnel_url" -f description='Isolated simulator tunnel ready' >/dev/null
announced=1
echo 'Authenticated simulator tunnel is ready.'

for ((i=0; i<720; i++)); do
  [ -f "$WDA_STOP_FILE" ] && exit 0
  kill -0 "$wda_pid" 2>/dev/null || { echo 'WDA exited.'; exit 1; }
  kill -0 "$proxy_pid" 2>/dev/null || { echo 'Proxy exited.'; exit 1; }
  kill -0 "$tunnel_pid" 2>/dev/null || { echo 'Tunnel exited.'; exit 1; }
  sleep 2
done
echo 'Tunnel lifetime expired.'
